import Foundation

func checkAdaptiveSampling() {
    var cadence = SamplingCadence()
    expect(cadence.interval == 1, "a new source starts with one-second observations")
    cadence.observe(down: 0, up: 0, elapsed: 9.75)
    expect(cadence.interval == 1, "a short quiet spell preserves the active cadence")
    cadence.observe(down: 0, up: 0, elapsed: 0.25)
    expect(cadence.interval == 3, "ten measured quiet seconds slow the sampler")
    cadence.observe(down: 0, up: 0, elapsed: 20)
    expect(cadence.interval == 8 && cadence.canCheckCoreActivity, "thirty quiet seconds enter the idle cadence")
    expect(cadence.automaticLatencyInterval == 180, "automatic latency checks also back off while idle")
    cadence.observe(down: 0, up: 0, elapsed: 29)
    expect(cadence.interval == 8, "medium idle lasts until sixty quiet seconds")
    cadence.observe(down: 0, up: 0, elapsed: 1)
    expect(cadence.interval == 20 && cadence.automaticLatencyInterval == 600 && cadence.canCheckCoreActivity,
           "deep idle requires a full minute of measured zero readings")

    var meter = FlowMeter()
    _ = meter.update([], at: 100)
    let burst = Connection(id: "burst", upload: 0, download: 800, chains: nil, metadata: nil)
    let observed = meter.update([burst], at: 106.25)
    expect(observed.down == 128 && observed.up == 0 && observed.elapsed == 6.25,
           "new data that arrived during an idle interval is measured over its true duration")
    cadence.observe(down: observed.down, up: observed.up, elapsed: observed.elapsed)
    expect(cadence.interval == 1, "one observed download burst immediately restores active cadence")
    expect(cadence.automaticLatencyInterval == 60, "activity restores the normal latency-check interval")
    let quiet = meter.update([], at: 107.25)
    cadence.observe(down: quiet.down, up: quiet.up, elapsed: quiet.elapsed)
    expect(cadence.interval == 1 && quiet.bytes == observed.bytes,
           "closing a burst neither drops bytes nor immediately slows the sampler")

    cadence.observe(down: 0, up: 0, elapsed: 31)
    cadence.observe(down: 0, up: 1, elapsed: 5)
    expect(cadence.interval == 1, "upload-only activity also restores active cadence")
    cadence.observe(down: 0, up: 0, elapsed: 31)
    cadence.observe(down: nil, up: nil, elapsed: nil)
    expect(cadence.interval == 1, "missing telemetry is excluded from measured idle time")
    cadence.observe(down: 0, up: 0, elapsed: 31)
    cadence.observe(down: 0, up: 0, elapsed: 5, forceFast: true)
    expect(cadence.interval == 1, "a manual test uses active cadence immediately")
    cadence.observe(down: 0, up: 0, elapsed: 31)
    cadence.reset()
    expect(cadence.interval == 1, "resetting after wake or a source change restores fast sampling")
}

func checkMinuteHistory() {
    var history = RateHistory()
    history.append(down: 8, up: 2, at: 100)
    history.append(down: 5, up: 3, at: 104)
    history.append(down: nil, up: nil, at: 105)
    history.append(down: 0, up: 0, at: 111.5)
    history.append(down: 7, up: 1, at: 160)
    expect(history.down.map(\.age) == [60, 56, 55, 48.5, 0],
           "idle points retain actual spacing within the sixty-second chart")
    expect(history.down.map(\.value) == [8, 5, nil, 0, 7] &&
           history.up.map(\.value) == [2, 3, nil, 0, 1],
           "missing samples remain gaps and observed zero remains a valid rate")
    history.append(down: 9, up: 5, at: 161)
    expect(history.down.map(\.age) == [57, 56, 49.5, 1, 0],
           "the oldest point expires by elapsed wall time")
    history = RateHistory()
    history.append(down: nil, up: nil, at: 162)
    expect(history.down.count == 1 && history.down[0].value == nil && history.up[0].value == nil,
           "starting a new graph drops values from the previous session")

    var idle = RateHistory()
    idle.append(down: nil, up: nil, at: 100)
    idle.append(down: 0, up: 6, at: 105, elapsed: 5)
    var lines = trendLines(for: idle.down)
    expect(lines.count == 1 && lines[0].map(\.age) == [5, 2.5, 0] && lines[0].allSatisfy { $0.value == 0 },
           "the first idle sample draws its measured five seconds without filling earlier history")
    for tick in 1...12 {
        idle.append(down: 0, up: 6, at: 105 + Double(tick) * 5, elapsed: 5)
    }
    idle.append(down: 7, up: 4, at: 166, elapsed: 1)
    lines = trendLines(for: idle.down)
    expect(lines.count == 1 && lines[0].first?.age == 60 && lines[0].last?.age == 0 &&
           lines[0].first?.value == 0 && lines[0].last?.value == 7,
           "a full minute of sparse valid intervals reaches both edges, including the partly clipped oldest interval")

    var recovering = RateHistory()
    recovering.append(down: 3, up: 2, at: 200, elapsed: 1)
    recovering.append(down: nil, up: 8, at: 205, elapsed: 5)
    recovering.append(down: 6, up: 0, at: 210, elapsed: 5)
    let downRuns = trendLines(for: recovering.down)
    expect(downRuns.count == 2 && downRuns[0].last?.age == 10 && downRuns[1].first?.age == 5 &&
           downRuns[1].last?.age == 0 && trendLines(for: recovering.up).count == 1,
           "a one-direction outage leaves exactly its unknown interval blank; upload continues through a valid zero")
    recovering.append(down: 1, up: 1, at: 220, elapsed: 1)
    expect(trendLines(for: recovering.up).count == 2 &&
           trendLines(for: recovering.up).last?.first?.age == 1,
           "a fresh reading after a delayed poll cannot backfill time outside its measured interval")

    var pointOnly = RateHistory()
    pointOnly.append(down: 2, up: nil, at: 250)
    pointOnly.append(down: 3, up: nil, at: 260)
    expect(trendLines(for: pointOnly.down).map(\.count) == [1, 1] && trendLines(for: pointOnly.up).isEmpty,
           "observations with unknown duration stay isolated; no trace appears without data")
}
