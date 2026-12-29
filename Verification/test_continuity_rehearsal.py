"""Offline checks only. No app, power assertion, private key or live server."""
from contextlib import redirect_stdout
import base64
import hashlib
import io
import json
from pathlib import Path
import plistlib
import runpy
import subprocess
import os
import tempfile
import time
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
lab = runpy.run_path(str(ROOT / 'Scripts/check-updates'))
ID = 'app.barspace.rehearsal.' + 'a' * 32


class ContinuityTests(unittest.TestCase):
    def setUp(self):
        (ROOT / '.build').mkdir(exist_ok=True)
        work = tempfile.TemporaryDirectory(dir=ROOT / '.build')
        self.addCleanup(work.cleanup)
        self.folder = Path(work.name)
        self.info = dict(id=ID, continuity=True, port=12345)

    def test_prepare(self):
        for enabled in (False, True):
            with self.subTest(enabled=enabled):
                folder = self.folder / str(enabled)
                folder.mkdir()
                info = dict(self.info) if enabled else dict(id=ID)
                src = lab['prepare'](folder, info)
                prefs = lab['fixture'](enabled)['preferences']
                self.assertFalse(prefs['clipboardRecording'])
                self.assertEqual('plugins' in prefs, enabled)
                self.assertEqual((src / 'App/Host/ContinuityRehearsal.swift').exists(), enabled)
                self.assertEqual((src / 'Modules/Sources/BarSpaceSystem/ContinuityPower.swift').exists(), enabled)
                self.assertEqual((src / 'UsageAgent/UsageAgent.swift').read_text(),
                                 (ROOT / 'UsageAgent/UsageAgent.swift').read_text().replace('app.barspace.mac', ID))
                self.assertIn('false && !testing && !recoveryRequired', (src / 'App/Host/AppModel.swift').read_text())
                self.assertIn(str(folder/'data'), (src/'Modules/Sources/BarSpaceCore/PreferencesRepository.swift').read_text())
                self.assertFalse(plistlib.loads((src/'Config/App.plist').read_bytes())['SUEnableAutomaticChecks'])
                extension = plistlib.loads((src/'Config/Share.plist').read_bytes())['NSExtension']
                self.assertEqual(extension['NSExtensionAttributes']['NSExtensionActivationRule'], 'FALSEPREDICATE')
                if enabled:
                    for path in (src / 'App').rglob('*.swift'):
                        self.assertNotRegex(path.read_text(), r'(?:NSPasteboard|(?:from|on|to|board):\s*|boardProvider = \{ )\.general\b')

    def test_server_uses_same_boot_relative_clock_as_host(self):
        start = time.clock_gettime_ns(time.CLOCK_UPTIME_RAW)
        receipt = lab['send_artifact'](io.BytesIO(b"test"), io.BytesIO(), True)
        self.assertLessEqual(start, receipt["beginNS"])
        self.assertLessEqual(receipt["beginNS"], time.clock_gettime_ns(time.CLOCK_UPTIME_RAW))

    def test_transport(self):
        target = self.folder / '9'
        target.mkdir()
        (target / 'appcast.xml').write_bytes(b'signed')
        image = target / 'example.dmg'
        image.write_bytes(b'abc')
        current = self.folder / 'current'
        current.write_text('bad')
        with patch('http.server.ThreadingHTTPServer') as server, redirect_stdout(io.StringIO()):
            lab['serve'](self.folder, self.info)
            address, handler = server.call_args.args
            self.assertEqual(address, ('127.0.0.1', 12345))
            def request(path):
                h = object.__new__(handler)
                h.path, h.wfile = path, io.BytesIO()
                h.send_response = lambda status: self.assertEqual(status, 200)
                h.send_header = lambda *args: None
                h.end_headers = lambda: None
                h.do_GET()
                return h.wfile.getvalue()
            self.assertEqual(request('/appcast.xml'), b'signed')
            self.assertEqual(request('/example.dmg'), b'`bc')
            proof = json.loads((self.folder/'bad-response.json').read_text())
            self.assertEqual(proof['sha256'], hashlib.sha256(b'`bc').hexdigest())
            current.write_text('9')
            self.assertEqual(request('/example.dmg'), b'abc')
            self.assertEqual(image.read_bytes(), b'abc')

    def test_swift_failure_classification_and_redaction(self):
        # Exercise the exact injectable classifier without compiling or launching the host.
        framework = ROOT / ('.build/Xcode/SourcePackages/artifacts/sparkle/Sparkle/'
                            'Sparkle.xcframework/macos-arm64_x86_64')
        source = (ROOT / 'Verification/ContinuityRehearsal.swift').read_text()
        code = 'import Foundation\nimport Sparkle\n' + source[source.index('enum ContinuityFailure {'):]
        code += """
let rejection = "此更新未正确签名，无法验证其真实性。请稍后再试或联系App开发者。"
func check(_ code: Int, _ info: [String: Any], _ expected: Bool, _ domain: String = SUSparkleErrorDomain) throws {
    let fields = ContinuityFailure.classify(NSError(domain: domain, code: code, userInfo: info))
    precondition((fields["signatureError"] as? Bool) == expected)
    let bytes = try JSONSerialization.data(withJSONObject: fields)
    let json = String(decoding: bytes, as: UTF8.self)
    precondition(!json.contains("secret") && !json.contains("未正确签名") && !json.contains("improperly signed"))
}
let signature = NSError(domain: SUSparkleErrorDomain, code: 3001)
let unrelated = NSError(domain: "secret", code: 3001, userInfo: [NSLocalizedDescriptionKey:"secret"])
try check(4005, [:], false)
try check(4005, [NSUnderlyingErrorKey: unrelated], false)
try check(4005, [NSLocalizedDescriptionKey: rejection], true)
try check(4005, [NSLocalizedFailureReasonErrorKey: rejection], true)
try check(4005, [NSLocalizedRecoverySuggestionErrorKey: "The update is improperly signed and could not be validated."], true)
try check(4005, [NSMultipleUnderlyingErrorsKey: [unrelated, signature]], true)
try check(4005, [NSUnderlyingErrorKey: signature], true)
try check(4005, [NSLocalizedDescriptionKey: rejection], false, "secret")
try check(4005, [NSLocalizedDescriptionKey: "安装失败，请重试"], false)
try check(3001, [:], true)
"""
        file = self.folder/'Classifier.swift'
        file.write_text(code)
        binary = self.folder/'classify'
        env = dict(os.environ, TMPDIR=str(self.folder))
        subprocess.run(['swiftc', '-swift-version', '6', '-warnings-as-errors', '-F', framework,
                        '-framework', 'Sparkle', '-Xlinker', '-rpath', '-Xlinker', framework,
                        file, '-o', binary], env=env, check=True)
        subprocess.run([binary], env=env, check=True)

    def signed_fixture(self):
        # RFC 8032 section 7.1 test 2. Public interoperability vector only.
        public = bytes.fromhex('3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c')
        signature = bytes.fromhex('92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da'
                                  '085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00')
        self.info['public'] = base64.b64encode(public).decode()
        target = self.folder / '9'
        target.mkdir()
        image = target / 'BarSpace-0.1.6.dmg'
        image.write_bytes(b'r')
        (target / 'appcast.xml').write_text(f"""<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
<channel><sparkle:bundleIdentifier>{ID}</sparkle:bundleIdentifier><item><sparkle:version>9</sparkle:version>
<enclosure length="1" url="http://127.0.0.1:12345/{image.name}" sparkle:edSignature="{base64.b64encode(signature).decode()}"/>
</item></channel></rss>""")
        receipt = self.folder / 'bad-response.json'
        receipt.write_text(json.dumps(dict(beginNS=18, sha256=hashlib.sha256(b's').hexdigest())))
        return receipt, image

    def test_independent_rejection_requires_exact_bytes_and_original_signature(self):
        receipt, image = self.signed_fixture()
        def verify():
            lab['verify_rejection'](self.folder, self.info, dict(endNS=15), dict(beginNS=20))
        with redirect_stdout(io.StringIO()):
            verify()
        receipt.write_text(json.dumps(dict(beginNS=1, sha256=hashlib.sha256(b's').hexdigest())))
        with self.assertRaisesRegex(SystemExit, 'Stale'):
            verify()
        receipt.write_text(json.dumps(dict(beginNS=18, sha256=hashlib.sha256(b'r').hexdigest())))
        with self.assertRaisesRegex(SystemExit, 'delivered bytes'):
            verify()
        image.write_bytes(b's')
        with self.assertRaisesRegex(SystemExit, 'signature check failed'):
            verify()

    def test_evidence_requires_pid_token_and_time_window(self):
        self.signed_fixture()
        def snapshot(stage, pid, build, ns, token):
            state = dict(bundle=ID, build=build, pid=pid, intact=True, beginNS=ns, endNS=ns+5, signatureError=True,
                         errorChain=[dict(sparkle=True, code=3001)])
            (self.folder / (stage+'.json')).write_text(json.dumps(state))
            sample = dict(bundle=ID, build=build, pid=pid, token=token, beginNS=ns+1, endNS=ns+2,
                          event='confirm', on=True, type='PreventUserIdleSystemSleep')
            with (self.folder / ('power-%d.jsonl'%pid)).open('a') as output:
                output.write(json.dumps(sample)+'\n')
        with redirect_stdout(io.StringIO()):
            snapshot('before', 11, '6', 10, 1)
            snapshot('abort', 11, '6', 20, 1)
            snapshot('after', 22, '9', 30, 2)
            lab['verify'](self.folder, self.info, True)
            lab['verify'](self.folder, self.info, False)
            path = self.folder / 'abort.json'
            row = dict(json.loads(path.read_text()), errorCode=4005, errorDomain='Sparkle',
                       errorChain=[dict(sparkle=True, code=4005)])
            path.write_text(json.dumps(row))
            with self.assertRaisesRegex(SystemExit, 'original host'):
                lab['verify'](self.folder, self.info, True)
            row['errorChain'][0]['signatureReason'] = True
            path.write_text(json.dumps(row))
            lab['verify'](self.folder, self.info, True)
            (self.folder/'bad-response.json').unlink()
            with self.assertRaisesRegex(SystemExit, 'Missing bad DMG delivery'):
                lab['verify'](self.folder, self.info, True)
            snapshot('abort', 11, '6', 40, 9)
            with self.assertRaisesRegex(SystemExit, 'original host'):
                lab['verify'](self.folder, self.info, True)
            snapshot('after', 11, '9', 50, 1)
            with self.assertRaisesRegex(SystemExit, 'new installation process'):
                lab['verify'](self.folder, self.info, False)
            path = self.folder / 'after.json'
            path.write_text(json.dumps(dict(json.loads(path.read_text()), pid=22)))
            with self.assertRaisesRegex(SystemExit, 'IOPM confirmation'):
                lab['verify'](self.folder, self.info, False)
