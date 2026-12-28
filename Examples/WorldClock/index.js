// Change both the short menu label and the IANA time zone, then reload.
const city = "TYO"
const timeZone = "Asia/Tokyo"

function render(now) {
  const clock = new Intl.DateTimeFormat("en-GB", {
    timeZone,
    hour: "2-digit",
    minute: "2-digit",
    hourCycle: "h23"
  })
  return city + " " + clock.format(now)
}
