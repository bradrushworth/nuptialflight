/// Marks a weather response read from an expired cache entry because the
/// refresh failed (see `WeatherFetcher._fetchCached`). Transient: never parsed
/// from or written to JSON.
///
/// Such weather may be SHOWN, so the page is not blank during an outage, but
/// it must never be RECORDED. It describes an earlier hour, up to 12 hours
/// earlier, and training reads a recording's `hourly[0]` as the hour of the
/// sighting and `daily[0]` as its day. `ReportApi` refuses to send it.
mixin ServedStale {
  bool servedStale = false;
}
