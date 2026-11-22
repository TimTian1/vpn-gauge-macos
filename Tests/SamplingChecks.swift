import Foundation

func checkAdaptiveSampling() {
    var cadence = SamplingCadence()
    expect(cadence.interval == 1, "a new source starts with one-second observations")
    cadence.observe(down: 0, up: 0, elapsed: 9.75)
    expect(cadence.interval == 1, "a short quiet spell preserves the active cadence")
    cadence.observe(down: 0, up: 0, elapsed: 0.25)
    expect(cadence.interval == 3, "ten measured quiet seconds slow the sampler")
    cadence.observe(down: 0, up: 0, elapsed: 20)
    expect(cadence.interval == 5, "thirty quiet seconds enter the idle cadence")
    expect(cadence.automaticLatencyInterval == 180, "automatic latency checks also back off while idle")
    cadence.observe(down: 0, up: 0, elapsed: 11)
    expect(cadence.interval == 5, "an extended quiet period remains at five seconds")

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
}
