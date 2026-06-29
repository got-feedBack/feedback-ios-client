(function () {
  'use strict';

  // Shared device registry and the live MIDIAccess object (set after first requestMIDIAccess call).
  var _inputs = {};   // id (string) -> MIDIInput-like object
  var _access = null; // the MIDIAccess object handed to the page

  // ---------------------------------------------------------------------------
  // Internal helpers
  // ---------------------------------------------------------------------------

  function makeMIDIInput(id, name, manufacturer) {
    return {
      id: id,
      name: name,
      manufacturer: manufacturer,
      type: 'input',
      state: 'connected',
      connection: 'open',
      version: '0.0',
      onmidimessage: null
    };
  }

  // MIDIInputMap: read-only Map-shaped object.
  // Plugins use .forEach, .has, and .get; .size is read via property access.
  function MIDIInputMap() {}
  MIDIInputMap.prototype = {
    constructor: MIDIInputMap,
    forEach: function (callback, thisArg) {
      var ids = Object.keys(_inputs);
      for (var i = 0; i < ids.length; i++) {
        callback.call(thisArg, _inputs[ids[i]], ids[i], this);
      }
    },
    has: function (id) {
      return Object.prototype.hasOwnProperty.call(_inputs, id);
    },
    get: function (id) {
      return _inputs[id] || undefined;
    },
    get size() {
      return Object.keys(_inputs).length;
    }
  };

  // MIDIOutputMap: empty — the app does not produce MIDI output.
  function MIDIOutputMap() {}
  MIDIOutputMap.prototype = {
    constructor: MIDIOutputMap,
    forEach: function () {},
    has: function () { return false; },
    get: function () { return undefined; },
    get size() { return 0; }
  };

  function makeMIDIAccess() {
    var inputMap  = new MIDIInputMap();
    var outputMap = new MIDIOutputMap();
    return {
      inputs:       inputMap,
      outputs:      outputMap,
      sysexEnabled: false,
      onstatechange: null
    };
  }

  // ---------------------------------------------------------------------------
  // Install navigator.requestMIDIAccess
  // ---------------------------------------------------------------------------

  if (typeof navigator !== 'undefined') {
    navigator.requestMIDIAccess = function (/* options */) {
      return new Promise(function (resolve) {
        if (!_access) {
          _access = makeMIDIAccess();
        }
        resolve(_access);
      });
    };
  }

  // ---------------------------------------------------------------------------
  // Native bridge — called by Swift via WKWebView.evaluateJavaScript
  // ---------------------------------------------------------------------------

  window.__midiShim = {

    // Called when a MIDI device becomes available (USB connect or BLE connect).
    addDevice: function (id, name, manufacturer) {
      if (Object.prototype.hasOwnProperty.call(_inputs, id)) return;
      var input = makeMIDIInput(id, name, manufacturer);
      _inputs[id] = input;
      if (_access && typeof _access.onstatechange === 'function') {
        _access.onstatechange({ port: input, type: 'statechange' });
      }
    },

    // Called when a MIDI device is removed (USB disconnect or BLE disconnect).
    removeDevice: function (id) {
      if (!Object.prototype.hasOwnProperty.call(_inputs, id)) return;
      var input = _inputs[id];
      input.state = 'disconnected';
      delete _inputs[id];
      if (_access && typeof _access.onstatechange === 'function') {
        _access.onstatechange({ port: input, type: 'statechange' });
      }
    },

    // Called for every incoming MIDI message. bytes is a plain JS Array [status, d1, d2].
    receiveMessage: function (id, bytes) {
      var input = _inputs[id];
      if (!input || typeof input.onmidimessage !== 'function') return;
      input.onmidimessage({ data: new Uint8Array(bytes), type: 'midimessage' });
    }
  };

})();
