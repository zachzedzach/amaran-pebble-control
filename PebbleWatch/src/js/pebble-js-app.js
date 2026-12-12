/* Set BASE to your private relay URL before building. */
var BASE = 'https://example.invalid/amaran';
var KEY = { command: 'command', value: 'value', relay: 'relay', connected: 'connected', brightness: 'brightness',
  kelvin: 'kelvin', power: 'power', watts: 'watts', session: 'session', sunrise: 'sunrise', sunset: 'sunset',
  energyKwh: 'energy_kwh', energyCost: 'energy_cost', energyWh: 'energy_wh', energyCostExact: 'energy_cost_exact',
  month: 'month', activity: 'activity', summary: 'summary', message: 'message', energySources: 'energy_sources',
  request: 'request', ack: 'ack', ackOk: 'ack_ok' };
var CMD = { sync: 0, power: 1, brighter: 2, dimmer: 3, warmer: 4,
  cooler: 5, sunrise: 6, sunset: 7, energy: 8, older: 9, newer: 10,
  activity: 11, preset: 12, setBrightness: 13, setCct: 14, setGrid: 15 };
var availableMonths = [];
var monthIndex = 0;
var latestState = {};
var requestBusy = false;
var queuedCommands = [];
var presets = [2700, 3000, 3500, 4000];

Pebble.addEventListener('ready', function() {
  console.log('Amaran relay ready');
  setInterval(function() { if (!requestBusy) sync(); }, 15000);
});
Pebble.addEventListener('appmessage', function(event) {
  var command = event.payload[KEY.command];
  if (command === undefined) return;
  queuedCommands.push({
    command: command,
    requestId: event.payload[KEY.request],
    value: event.payload[KEY.value],
    brightness: event.payload[KEY.brightness],
    kelvin: event.payload[KEY.kelvin]
  });
  runNext();
});

function get(path, callback) {
  request('GET', path, null, callback);
}
function post(path, body, callback) {
  request('POST', path, body, callback);
}
function request(method, path, body, callback) {
  var xhr = new XMLHttpRequest();
  xhr.open(method, BASE + path, true);
  xhr.timeout = 2000;
  xhr.setRequestHeader('X-Amaran-Device', 'pebble-watch');
  xhr.setRequestHeader('X-Amaran-Name', 'Pebble%20watch');
  if (body) xhr.setRequestHeader('Content-Type', 'application/json');
  xhr.onload = function() {
    var data = null;
    try { data = xhr.responseText ? JSON.parse(xhr.responseText) : {}; } catch (e) {}
    callback(xhr.status >= 200 && xhr.status < 300 ? null : 'HTTP ' + xhr.status, data);
  };
  xhr.onerror = function() { callback('Relay not reachable', null); };
  xhr.ontimeout = function() { callback('Relay timed out', null); };
  xhr.send(body ? JSON.stringify(body) : null);
}
function send(payload) {
  Pebble.sendAppMessage(payload, function() {}, function() {});
}
function sendAck(requestId, ok) {
  if (requestId === undefined) return;
  var payload = {};
  payload[KEY.ack] = requestId;
  payload[KEY.ackOk] = ok ? 1 : 0;
  Pebble.sendAppMessage(payload, function() {}, function() {});
}
function formatEnergy(summary, label) {
  if (!summary) return;
  var wh = Math.max(0, Number(summary.wattHours) || 0);
  var kwh = wh / 1000;
  var cost = energyCost(kwh);
  var payload = {};
  payload[KEY.month] = label || summary.monthLabel || summary.month || 'Energy use';
  payload[KEY.energyKwh] = kwh.toFixed(2) + ' kWh';
  payload[KEY.energyWh] = wh.toFixed(6) + ' Wh';
  payload[KEY.energyCost] = '$' + cost.toFixed(2);
  payload[KEY.energyCostExact] = '$' + cost.toFixed(8);
  payload[KEY.summary] = kwh.toFixed(2) + ' kWh · $' + cost.toFixed(2);
  payload[KEY.energySources] = (summary.sources || []).slice(0, 8).map(function(source) {
    var name = String(source.name || 'Other').replace(/[;|]/g, ' ').substring(0, 20);
    return name + '|' + (Math.max(0, Number(source.kilowattHours) || 0)).toFixed(2);
  }).join(';').substring(0, 190);
  send(payload);
}
function energyCost(kwh) {
  return Math.min(kwh, 500) * 0.07 + Math.max(0, Math.min(kwh - 500, 500)) * 0.11 + Math.max(0, kwh - 1000) * 0.13;
}
function statePayload(state, message) {
  latestState = state || latestState;
  var payload = {};
  payload[KEY.relay] = state ? 1 : 0;
  payload[KEY.connected] = state && state.connected ? 1 : 0;
  payload[KEY.brightness] = Math.round(Number(state && state.brightness) || 0);
  payload[KEY.kelvin] = Math.round(Number(state && state.kelvin) || 2700);
  payload[KEY.power] = state && state.power ? 1 : 0;
  payload[KEY.watts] = state && state.power ? Math.round(229 * (Number(state.brightness) || 0) / 100) : 0;
  payload[KEY.session] = sessionLabel(state && state.energySession);
  payload[KEY.sunrise] = state && state.sunriseEnabled ? 1 : 0;
  payload[KEY.sunset] = state && state.sunsetEnabled ? 1 : 0;
  payload[KEY.message] = message || (state && state.connected ? 'Ready' : 'Light offline');
  send(payload);
}
function sessionLabel(session) {
  if (!session || !session.on) return 'Session · 0 Wh';
  var wh = Number(session.wattHours) || 0;
  var minutes = Number(session.elapsedSeconds) ? Math.floor(session.elapsedSeconds / 60) : 0;
  return 'Session · ' + Math.round(wh) + ' Wh · ' + minutes + 'm';
}
function sync(callback) {
  get('/api/state', function(error, state) {
    if (error) { statePayload(null, error); if (callback) callback(error); return; }
    statePayload(state, 'Ready');
    if (state && state.energySession) {
      var session = state.energySession;
      sendSession(session);
    }
    if (callback) callback(null);
  });
}
function sendSession(session) {
  var payload = {};
  payload[KEY.session] = sessionLabel(session);
  send(payload);
}
function loadEnergy(index, callback) {
  var month = availableMonths[index] && availableMonths[index].month;
  var path = '/api/energy' + (month ? '?month=' + encodeURIComponent(month) : '');
  get(path, function(error, data) {
    if (!error && data) {
      if (data.availableMonths && data.availableMonths.length) {
        availableMonths = data.availableMonths;
        monthIndex = Math.max(0, Math.min(index, availableMonths.length - 1));
      }
      formatEnergy(data, (data.monthLabel || data.month || 'Energy use'));
    }
    if (callback) callback(error);
  });
}
function loadActivity(callback) {
  get('/api/activity', function(error, data) {
    var event = data && data.events && data.events.length ? data.events[data.events.length - 1] : null;
    var label = event ? (event.name || 'Light') + ' · ' + (event.action || 'Changed the light') : 'No recent changes';
    var payload = {}; payload[KEY.activity] = label.substring(0, 90); send(payload);
    if (callback) callback(error);
  });
}
function sendSimple(path, body, done) {
  post(path, body, function(error) {
    sync(function(syncError) {
      if (error || syncError) {
        var payload = {};
        payload[KEY.message] = error || syncError;
        send(payload);
      }
      if (done) done(error || syncError);
    });
  });
}
function sendNudge(axis, delta, done) {
  post('/api/nudge', { axis: axis, delta: delta }, function(error) {
    if (error) {
      var payload = {}; payload[KEY.message] = error; send(payload);
    } else if (axis === 'brightness') {
      latestState.brightness = Math.max(0, Math.min(100,
        (Number(latestState.brightness) || 0) + delta));
      statePayload(latestState, 'Ready');
    } else {
      latestState.kelvin = Math.max(2700, Math.min(4000,
        (Number(latestState.kelvin) || 2700) + delta));
      statePayload(latestState, 'Ready');
    }
    if (done) done(error);
  });
}
function sendAbsolute(path, key, value, done) {
  value = Number(value) || 0;
  if (key === 'kelvin') value = Math.max(2700, Math.min(4000, value));
  post(path, { value: value }, function(error) {
    if (error) {
      var payload = {}; payload[KEY.message] = error; send(payload);
    } else {
      latestState[key] = value;
      statePayload(latestState, 'Ready');
    }
    if (done) done(error);
  });
}
function showOffline(done) {
  var payload = {}; payload[KEY.message] = 'Light offline'; send(payload);
  if (done) done('Light offline');
}
function runNext() {
  if (requestBusy || !queuedCommands.length) return;
  requestBusy = true;
  var item = queuedCommands.shift();
  var command = item.command;
  function finish(error) {
    requestBusy = false;
    sendAck(item.requestId, !error);
    runNext();
  }
  if (command === CMD.sync) {
    sync(function(syncError) {
      loadEnergy(monthIndex, function(energyError) {
        loadActivity(function(activityError) { finish(syncError || energyError || activityError); });
      });
    });
  } else if (command === CMD.power) {
    sync(function(error) {
      if (error || !latestState.connected) { showOffline(finish); return; }
      sendSimple('/api/power', { on: !latestState.power }, finish);
    });
  } else if (command === CMD.brighter || command === CMD.dimmer) {
    if (!latestState.connected) { showOffline(finish); return; }
    sendNudge('brightness', command === CMD.brighter ? 1 : -1, finish);
  } else if (command === CMD.warmer || command === CMD.cooler) {
    if (!latestState.connected) { showOffline(finish); return; }
    sendNudge('cct', command === CMD.cooler ? 50 : -50, finish);
  } else if (command === CMD.setBrightness) {
    if (!latestState.connected) { showOffline(finish); return; }
    sendAbsolute('/api/brightness', 'brightness', item.value, finish);
  } else if (command === CMD.setCct) {
    if (!latestState.connected) { showOffline(finish); return; }
    sendAbsolute('/api/cct', 'kelvin', item.value, finish);
  } else if (command === CMD.setGrid) {
    if (!latestState.connected) { showOffline(finish); return; }
    item.kelvin = Math.max(2700, Math.min(4000, Number(item.kelvin) || 2700));
    sendAbsolute('/api/brightness', 'brightness', item.brightness, function(error) {
      if (error) { finish(error); return; }
      sendAbsolute('/api/cct', 'kelvin', item.kelvin, finish);
    });
  } else if (command === CMD.sunrise || command === CMD.sunset) {
    var name = command === CMD.sunrise ? 'sunrise' : 'sunset';
    var enabled = name === 'sunrise' ? !latestState.sunriseEnabled : !latestState.sunsetEnabled;
    sendSimple('/api/schedule', { name: name, enabled: enabled }, finish);
  } else if (command === CMD.preset) {
    if (!latestState.connected) { showOffline(finish); return; }
    var current = Number(latestState.kelvin) || 2700, next = presets[0];
    for (var i = 0; i < presets.length; i++) if (presets[i] > current) { next = presets[i]; break; }
    sendSimple('/api/cct', { value: next }, finish);
  } else if (command === CMD.energy) {
    loadEnergy(monthIndex, finish);
  } else if (command === CMD.older || command === CMD.newer) {
    monthIndex = Math.max(0, Math.min(availableMonths.length - 1, monthIndex + (command === CMD.older ? 1 : -1)));
    loadEnergy(monthIndex, finish);
  } else if (command === CMD.activity) {
    loadActivity(finish);
  } else finish();
}
