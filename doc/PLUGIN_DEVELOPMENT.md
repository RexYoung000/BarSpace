# Build a world clock for BarSpace

[简体中文](PLUGIN_DEVELOPMENT-zh.md) · [Example files](../Examples/WorldClock) · [Native integration](PLUGINS.md) · [Contributing](../CONTRIBUTING.md)

Local plugin API 1 is experimental. Check for **Settings → Plugins → Add Plugin**. Use BarSpace 0.1.4 or later, or [build the host from source](DEVELOPMENT.md). Editing a local plugin then requires only a text editor.

## Install the example

1. Choose **Settings → Plugins → Add Plugin → Export World Clock Example…**. Select a parent folder without an existing WorldClock subfolder. BarSpace saves an editable copy and opens a review sheet. Cancelling the installation leaves the exported files in place.
2. Review the folder, name, author, version and ID. Author details come from the files and are unverified. Only run code you trust. Choose **Install and Enable**. BarSpace tests the script before saving the installed copy. Tokyo time, for example `TYO 09:00`, appears in Community Plugins and the menu bar. Click the time to find its settings.
3. Already have the [example folder](../Examples/WorldClock)? Choose **Add from Folder…** and select the directory that contains both files.

## Change the city

In the exported [index.js](../Examples/WorldClock/index.js), change the two constants.

```js
const city = "NYC"
const timeZone = "America/New_York"
```

Save, click the circular arrow on the World Clock row, select the same folder and confirm. The menu bar now shows New York time. Try `LON` and `Europe/London` next. An IANA zone name accounts for daylight saving time. Entering `Invalid/City` will fail the test run and preserve the previous version. Correct the name and reload.

To display Tokyo and New York together, duplicate the folder. Set one script to `TYO` and `Asia/Tokyo`, the other to `NYC` and `America/New_York`. Reload the original plugin. Give the copy a unique `id`, such as `dev.alex.new-york`, and change its `name` and `author` in [plugin.json](../Examples/WorldClock/plugin.json). Add it as a new plugin. Keep the same ID when reloading an existing one.

## Create a plugin

Create two regular UTF-8 files in a new folder. Links, imports and module syntax are unsupported. This example shows UTC.

`plugin.json` requires the eight fields below and accepts up to 4,096 bytes. You may also include the optional keywords field.

```json
{
  "apiVersion": 1,
  "id": "dev.alex.utc",
  "name": "UTC Clock",
  "author": "Alex",
  "version": "1.0.0",
  "entry": "index.js",
  "locations": ["menu"],
  "permissions": []
}
```

Save this as `index.js` next to the manifest. The script limit is 8,192 bytes.

```js
function render(now) {
  return "UTC " + new Date(now).toISOString().slice(11, 16)
}
```

| Field | API 1 contract |
|---|---|
| ID and version | Use at least two dot-separated components, up to 80 characters total. Start each component with a lowercase ASCII letter. Continue with lowercase letters, digits or hyphens. The prefix `app.barspace.` is reserved. Use three numeric version components of 1–6 digits each. |
| Name and author | Each is a single line of 1–40 characters. The plugin supplies the name, author and version. |
| Entry and permissions | Keep apiVersion, entry, locations and permissions as shown above. Only menu text is supported. |
| Invocation | Synchronous `render(now)` receives a Unix timestamp in milliseconds. Each invocation has a fresh context. BarSpace calls the function on enable, reload, wake and each minute. |
| Return value | One plain string of 1–16 characters and at most 96 UTF-8 bytes. No leading or trailing whitespace, control characters or line breaks. Do not return objects, promises or markup. |
| Limits | Two seconds per run. A watchdog stops the worker if sampled resident memory exceeds 96 MiB. The preview supports four installed plugins. |

<a id="metadata-compatibility"></a>
### Sharing a plugin library with older builds

Starting with 0.1.5 (4) Daily, the name, author and each keyword still have a 40-character limit. The whole plugin.json file still has a 4,096-byte limit. A field containing combining characters may exceed 160 UTF-8 bytes. After importing or reloading such a plugin, manually switching to an older build may make the entire library unreadable in that build. Reopen it in a compatible version and keep the library file. For older builds, keep each field within both 40 characters and 160 UTF-8 bytes.

## Help people find the plugin

Add an optional `keywords` field to the manifest. Here is its value. See the [complete example](../Examples/WorldClock/plugin.json).

```json
{
  "zh-Hans": ["世界时钟", "时区", "东京", "时间"],
  "en": ["time zone", "Tokyo", "time"]
}
```

Provide one or both supported languages, zh-Hans and en. Each takes 1–16 terms, each a single line of 1–40 characters without surrounding whitespace. Search uses the interface language and falls back to English. Name, author and ID remain searchable. Older manifests still work. Reload a revised manifest to apply its keywords. When changing cities, update the keywords too.

## Debug and uninstall

- For load errors, check file sizes, filenames, syntax and top-level code. For execution errors, check the function name, time zone and return type. A separate sandboxed JavaScriptCore process runs the script. It exposes no network, file, clipboard, shell or native BarSpace APIs.
- Clear **Menu Bar** to hide the text while keeping updates in Settings. Turn the switch off to stop execution. Turning it back on preserves visibility. Runtime failures appear under **Needs Setup**. Retry the installed version or reload an edited one.
- BarSpace stores the confirmed snapshot. Changes to the source folder take effect only when you reload. Click the trash icon and confirm to remove the installed copy and its preferences. Your original files remain. Isolated debug sessions keep installations in memory only.
- To share your own plugin, provide your files, version, license, support contact and installation instructions. Recipients select the folder locally. There is no online catalog or automatic update service for plugins. For bundled contributions, read [Contributing](../CONTRIBUTING.md) and the [CLA](../CLA.md). System monitors and privileged tools use the separate [native integration path](PLUGINS.md).
