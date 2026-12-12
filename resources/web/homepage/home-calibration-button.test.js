const assert = require("assert");
const fs = require("fs");
const path = require("path");
const vm = require("vm");

function loadCalibrationPage() {
  const sent = [];

  function fakeJQuery() {
    const node = {
      length: 0,
      hide() { return node; },
      show() { return node; },
      attr() { return node; },
      is() { return false; },
      offset() { return { top: 0, left: 0 }; },
      width() { return 100; },
      height() { return 100; },
      trigger() { return node; },
      off() { return node; },
      on() { return node; },
      click() { return node; },
      find() { return node; },
      first() { return node; }
    };
    return node;
  }

  const ctx = {
    console, JSON, Date, Math,
    $: fakeJQuery,
    SendWXMessage: message => sent.push(message)
  };
  ctx.window = ctx;
  vm.createContext(ctx);
  vm.runInContext(
    fs.readFileSync(path.join(__dirname, "js/home-calibration-button.js"), "utf8"),
    ctx
  );

  return { ctx, sent };
}

const page = loadCalibrationPage();

// Test that each calibration item's onClick handler sends the correct command
// Mirrors CalibKind in src/slic3r/GUI/MainFrame.hpp.
const kindNames = {
  0: "cali_temperature",
  1: "cali_max_volumetric_speed",
  2: "cali_pressure_advance",
  3: "cali_flow_ratio",
  4: "cali_retraction",
  5: "cali_cornering",
  6: "cali_input_shaping_frequency",
  7: "cali_input_shaping_damping",
  8: "cali_vfa"
};

const html = fs.readFileSync(path.join(__dirname, "index.html"), "utf8");

// Extract all OnSelectCalibrationTest calls from the HTML
const onClickMatches = [...html.matchAll(/onClick="OnSelectCalibrationTest\((\d+)\)"/g)];
assert.ok(onClickMatches.length >= 9, "HTML should have 9 calibration items with onClick handlers");

for (const match of onClickMatches) {
  const kind = Number(match[1]);
  page.sent.length = 0;
  page.ctx.OnSelectCalibrationTest(kind);
  assert.strictEqual(page.sent.length, 1, `kind ${kind} should send a message`);
  const message = JSON.parse(page.sent[0]);
  assert.strictEqual(message.command, "homepage_calibration_test", `kind ${kind} command`);
  assert.strictEqual(message.data.kind, String(kind), `kind ${kind} ordinal`);
}

// Verify each CalibKind appears exactly once in the HTML
const tiles = [...html.matchAll(/OnSelectCalibrationTest\((\d+)\)[\s\S]{0,600}?CalibrationItemName">\s*<span data-i18n="([^"]+)"/g)]
  .map(match => ({ kind: Number(match[1]), name: match[2] }));

assert.strictEqual(tiles.length, 9, "every CalibKind has one tile");

for (const tile of tiles)
  assert.strictEqual(tile.name, kindNames[tile.kind], `tile ${tile.kind} must open ${kindNames[tile.kind]}`);

assert.deepStrictEqual(
  [...new Set(tiles.map(tile => tile.kind))].sort(),
  [0, 1, 2, 3, 4, 5, 6, 7, 8],
  "each ordinal appears exactly once"
);

console.log("home-calibration-button: ok");