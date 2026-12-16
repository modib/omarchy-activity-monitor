const assert = require("node:assert/strict")
const { readFileSync } = require("node:fs")
const { join } = require("node:path")
const { test } = require("node:test")
const vm = require("node:vm")
const source = readFileSync(join(__dirname, "../Model.js"), "utf8")
const model = {}
vm.runInNewContext(source.replace(/^\.pragma library/, ""), model)
const agx = model.parseAgxStats

test("legacy AGX frequencies describe a request", () => {
  const result = agx("power_mw 1250\nutil1 10\nutil4 12\nrequested_frequency_hz 444000000")
  assert.deepEqual({ ...result }, { watts: 1.25, percent: 12, mhz: 444, requested: true })
  assert.equal(model.formatAgxClock(result.mhz), "444 MHz")
  assert.equal(model.formatAgxClock(1398), "1.4 GHz")
  assert.equal(agx("util1 0").percent, 0)
})

test("unsupported fields and empty snapshots stay unavailable", () => {
  for (const raw of [null, "", "util4 101\npower_mw -1", "requested_frequency_hz unsupported",
    "requested_frequency_hz 0", "requested_frequency_hz 42MHz", "temperature_raw 123"]) {
    assert.deepEqual({ ...agx(raw) }, { watts: -1, percent: -1, mhz: -1, requested: false })
    assert.equal(model.formatAgxClock(agx(raw).mhz), "–")
  }
})

test("qualified AGX statuses independently invalidate stale fields", () => {
  const raw = "util_device_percent 32\nutil4 30\nachieved_frequency_hz 1234000000\nrequested_frequency_hz 1400000000\n"
  const valid = agx(raw + "pstate_status valid\nutilisation_status valid")
  assert.equal(valid.percent, 32)
  assert.equal(valid.mhz, 1234)
  assert.equal(valid.requested, false)
  for (const status of ["stale", "unsupported", "unavailable"]) {
    assert.equal(agx(raw + "pstate_status " + status).mhz, -1)
    assert.equal(agx(raw + "utilisation_status " + status).percent, -1)
  }
  assert.equal(agx(raw + "achieved_frequency_hz 0").mhz, -1)
})

test("generic conversion, formatting, adapter choice and NVIDIA CSV", () => {
  assert.equal(model.toNumber("", -1), 0)
  assert.equal(model.toNumber("N/A", -1), -1)
  assert.equal(model.formatGhz(444), "0.4 GHz")
  const probe = model.parseProbe('{"gpus":[{"kind":"i915"},{"kind":"nvidia"}]}')
  assert.equal(model.pickGpu(probe.gpus, "auto").kind, "i915")
  assert.equal(model.pickGpu(probe.gpus, "nvidia").kind, "nvidia")
  assert.deepEqual({ ...model.parseNvidia("42, 64, 1024, 8192, [N/A], 1200") },
    { busy: 42, tempC: 64, vramUsedBytes: 1073741824, vramTotalBytes: 8589934592, watts: -1, mhz: 1200 })
})
