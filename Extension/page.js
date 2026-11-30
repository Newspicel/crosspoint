// Crosspoint: per-tab volume, page side.
//
// Runs in the page's own JavaScript world (MAIN) at document_start in every
// frame, before any page script. It scales everything the frame plays by one
// number, the tab gain (0...1), without the page noticing:
//
//   * <audio>/<video>: the `volume` accessor of HTMLMediaElement is replaced.
//     The page reads and writes its own "logical" volume, the element really
//     plays at logical × tab gain.
//   * Web Audio: connections to an AudioDestinationNode are redirected through
//     one GainNode per AudioContext whose gain is the tab gain.
//
// The tab gain arrives from relay.js (the isolated-world script that can talk
// to the extension) as a CustomEvent on `document`.
(() => {
  'use strict';

  const MARK = '__crosspoint_786a961a2be057e38ca51e90';
  const EVENT = 'crosspoint-gain-786a961a2be057e38ca51e90';
  const READY_EVENT = EVENT + '-ready';

  // sites.js ran right before this file and left the table of synced sites.
  // Take it away at once: this is the page's world, and the page has no
  // business with it.
  const SITES = '__crosspoint_sites_786a961a2be057e38ca51e90';
  const siteTable = globalThis[SITES];
  try {
    delete globalThis[SITES];
  } catch (error) {
    // Stays where it is.
  }

  // Injected twice (extension reloaded while the page stayed open): the first
  // copy keeps working, it listens for the same event.
  if (window[MARK]) return;
  try {
    Object.defineProperty(window, MARK, { value: true });
  } catch (error) {
    return;
  }

  let tabGain = 1;

  const hasWeakRefs = typeof WeakRef === 'function';
  /** A set that does not keep its members alive. */
  function makeWeakCollection() {
    const refs = new Set();
    const registry = typeof FinalizationRegistry === 'function'
      ? new FinalizationRegistry((ref) => refs.delete(ref))
      : null;
    return {
      add(object) {
        const ref = hasWeakRefs ? new WeakRef(object) : { deref: () => object };
        refs.add(ref);
        if (registry) registry.register(object, ref);
      },
      forEach(callback) {
        for (const ref of refs) {
          const object = ref.deref();
          if (object) callback(object);
          else refs.delete(ref);
        }
      },
    };
  }

  // ---------------------------------------------------------------------
  // Media elements
  // ---------------------------------------------------------------------

  const MediaElement = window.HTMLMediaElement;
  const mediaProto = MediaElement && MediaElement.prototype;
  const volumeDescriptor = mediaProto && Object.getOwnPropertyDescriptor(mediaProto, 'volume');
  const nativeGetVolume = volumeDescriptor && volumeDescriptor.get;
  const nativeSetVolume = volumeDescriptor && volumeDescriptor.set;
  const canPatchMedia = Boolean(nativeGetVolume && nativeSetVolume && volumeDescriptor.configurable);

  /** element -> the volume the page believes it has set */
  const logicalVolume = new WeakMap();
  /** Elements whose sound goes into a Web Audio graph instead of straight out. */
  const routedIntoGraph = new WeakSet();
  const knownElements = makeWeakCollection();

  // An element that feeds a MediaElementAudioSourceNode is already scaled by
  // the context's gain node. Scaling its volume too would apply the gain twice.
  function factorFor(element) {
    return routedIntoGraph.has(element) ? 1 : tabGain;
  }

  function apply(element) {
    const logical = logicalVolume.get(element);
    if (logical === undefined) return;
    const target = logical * factorFor(element);
    try {
      if (Math.abs(nativeGetVolume.call(element) - target) > 1e-9) {
        nativeSetVolume.call(element, target);
      }
    } catch (error) {
      // Not worth breaking the page for.
    }
  }

  // The built-in controls change the real volume without going through the
  // patched setter. Take such a change as the user's new logical volume.
  function onVolumeChange(event) {
    const element = event.currentTarget;
    const logical = logicalVolume.get(element);
    if (logical === undefined) return;
    let real;
    try {
      real = nativeGetVolume.call(element);
    } catch (error) {
      return;
    }
    const factor = factorFor(element);
    if (Math.abs(real - logical * factor) <= 1e-6) return;
    logicalVolume.set(element, factor > 0 ? Math.min(1, real / factor) : real);
    apply(element);
  }

  // `logical` is given when the page is setting a volume right now; otherwise
  // the element's current volume is what the page last asked for.
  function track(element, logical) {
    if (!canPatchMedia || logicalVolume.has(element)) return;
    let current;
    try {
      current = nativeGetVolume.call(element);
    } catch (error) {
      return; // Not a media element of this frame.
    }
    logicalVolume.set(element, logical === undefined ? current : logical);
    knownElements.add(element);
    element.addEventListener('volumechange', onVolumeChange);
    if (logical === undefined) apply(element);
  }

  function sweep(root) {
    try {
      if (root instanceof MediaElement) track(root);
      if (typeof root.querySelectorAll === 'function') {
        // Not forEach(track): the index would arrive as the logical volume.
        for (const element of root.querySelectorAll('audio,video')) track(element);
      }
    } catch (error) {
      // Ignore nodes we cannot inspect.
    }
  }

  function onPlay(event) {
    if (event.target instanceof MediaElement) track(event.target);
  }

  if (canPatchMedia) {
    const patched = Object.getOwnPropertyDescriptor({
      get volume() {
        const real = nativeGetVolume.call(this); // Throws for a wrong receiver, like the original.
        track(this);
        const logical = logicalVolume.get(this);
        return logical === undefined ? real : logical;
      },
      set volume(value) {
        const number = +value;
        if (!(number >= 0 && number <= 1)) {
          // Out of range or not a number: the original throws the right error.
          nativeSetVolume.call(this, value);
          return;
        }
        nativeGetVolume.call(this); // Throws for a wrong receiver before we keep anything.
        track(this, number);
        logicalVolume.set(this, number);
        nativeSetVolume.call(this, number * factorFor(this));
      },
    }, 'volume');

    Object.defineProperty(mediaProto, 'volume', {
      configurable: true,
      enumerable: volumeDescriptor.enumerable,
      get: patched.get,
      set: patched.set,
    });

    // Elements that never touch `volume` are found when they start playing…
    const nativePlay = mediaProto.play;
    if (typeof nativePlay === 'function') {
      mediaProto.play = {
        play() {
          try {
            if (this instanceof MediaElement) track(this);
          } catch (error) {
            // Fall through to the original.
          }
          return nativePlay.apply(this, arguments);
        },
      }.play;
    }

    // …or when they enter the document.
    const observer = new MutationObserver((records) => {
      for (const record of records) {
        for (const node of record.addedNodes) {
          if (node.nodeType === 1) sweep(node);
        }
      }
    });
    const observe = (root) => {
      try {
        observer.observe(root, { childList: true, subtree: true });
        // Media events do not bubble, but they can be captured on the way down.
        root.addEventListener('play', onPlay, true);
      } catch (error) {
        // Ignore.
      }
    };
    observe(document);
    sweep(document);

    // Shadow trees are invisible to the observer on the document.
    const nativeAttachShadow = window.Element && Element.prototype.attachShadow;
    if (typeof nativeAttachShadow === 'function') {
      Element.prototype.attachShadow = {
        attachShadow() {
          const root = nativeAttachShadow.apply(this, arguments);
          observe(root);
          return root;
        },
      }.attachShadow;
    }
  }

  // ---------------------------------------------------------------------
  // Web Audio
  // ---------------------------------------------------------------------

  const AudioNodeClass = window.AudioNode;
  const DestinationClass = window.AudioDestinationNode;
  const BaseContextClass = window.BaseAudioContext;
  const OfflineContextClass = window.OfflineAudioContext;

  /** context -> our GainNode in front of its destination */
  const contextGains = new WeakMap();
  const knownContexts = makeWeakCollection();

  if (AudioNodeClass && DestinationClass && BaseContextClass) {
    const nativeConnect = AudioNodeClass.prototype.connect;
    const nativeDisconnect = AudioNodeClass.prototype.disconnect;
    const nativeCreateGain = BaseContextClass.prototype.createGain;
    const slice = Array.prototype.slice;

    // Offline contexts render into a buffer nobody hears; leave their data alone.
    const isSpeakerDestination = (node) => {
      try {
        return node instanceof DestinationClass
          && !(OfflineContextClass && node.context instanceof OfflineContextClass);
      } catch (error) {
        return false;
      }
    };

    // The gain node must mix its inputs exactly like the destination would,
    // otherwise sources with different channel layouts change in level.
    const mirrorChannels = (gain, destination) => {
      try {
        if (gain.channelCount !== destination.channelCount) gain.channelCount = destination.channelCount;
        if (gain.channelCountMode !== 'explicit') gain.channelCountMode = 'explicit';
        if (gain.channelInterpretation !== destination.channelInterpretation) {
          gain.channelInterpretation = destination.channelInterpretation;
        }
      } catch (error) {
        // Keep the defaults.
      }
    };

    const gainFor = (context, create) => {
      let gain = contextGains.get(context);
      if (!gain && create) {
        gain = nativeCreateGain.call(context);
        gain.gain.value = tabGain;
        nativeConnect.call(gain, context.destination);
        contextGains.set(context, gain);
        knownContexts.add(context);
      }
      if (gain) mirrorChannels(gain, context.destination);
      return gain;
    };

    if (typeof nativeConnect === 'function' && typeof nativeCreateGain === 'function') {
      AudioNodeClass.prototype.connect = {
        connect(destination) {
          if (isSpeakerDestination(destination)) {
            let gain = null;
            try {
              gain = gainFor(destination.context, true);
            } catch (error) {
              gain = null;
            }
            if (gain && gain !== this) {
              const args = slice.call(arguments);
              args[0] = gain;
              nativeConnect.apply(this, args);
              return destination; // connect() returns the node it was given.
            }
          }
          return nativeConnect.apply(this, arguments);
        },
      }.connect;
    }

    if (typeof nativeDisconnect === 'function') {
      AudioNodeClass.prototype.disconnect = {
        disconnect() {
          const destination = arguments[0];
          if (arguments.length > 0 && isSpeakerDestination(destination)) {
            const gain = contextGains.get(destination.context);
            if (gain && gain !== this) {
              const args = slice.call(arguments);
              args[0] = gain;
              try {
                return nativeDisconnect.apply(this, args);
              } catch (error) {
                // Connected directly before this script was there: fall through.
              }
            }
          }
          return nativeDisconnect.apply(this, arguments);
        },
      }.disconnect;
    }

    // Elements captured by a MediaElementAudioSourceNode play through the graph.
    const markRouted = (element) => {
      try {
        if (canPatchMedia && element instanceof MediaElement) {
          track(element);
          routedIntoGraph.add(element);
          apply(element);
        }
      } catch (error) {
        // Ignore.
      }
    };

    const ContextClass = window.AudioContext;
    const nativeCreateSource = ContextClass && ContextClass.prototype.createMediaElementSource;
    if (typeof nativeCreateSource === 'function') {
      ContextClass.prototype.createMediaElementSource = {
        createMediaElementSource(mediaElement) {
          const node = nativeCreateSource.apply(this, arguments);
          markRouted(mediaElement);
          return node;
        },
      }.createMediaElementSource;
    }

    const SourceNodeClass = window.MediaElementAudioSourceNode;
    if (typeof SourceNodeClass === 'function' && typeof Proxy === 'function') {
      window.MediaElementAudioSourceNode = new Proxy(SourceNodeClass, {
        construct(target, args, newTarget) {
          const node = Reflect.construct(target, args, newTarget);
          markRouted(args[1] && args[1].mediaElement);
          return node;
        },
      });
    }
  }

  // ---------------------------------------------------------------------
  // The tab gain
  // ---------------------------------------------------------------------

  function setTabGain(value) {
    const gain = Math.min(1, Math.max(0, value));
    if (gain === tabGain) return;
    tabGain = gain;

    knownElements.forEach(apply);

    knownContexts.forEach((context) => {
      const node = contextGains.get(context);
      if (!node) return;
      try {
        // A short glide instead of a step, so dragging a slider does not click.
        const now = context.currentTime;
        node.gain.cancelScheduledValues(now);
        node.gain.setTargetAtTime(tabGain, now, 0.015);
      } catch (error) {
        try {
          node.gain.value = tabGain;
        } catch (ignored) {
          // The context is gone.
        }
      }
    });
  }

  document.addEventListener(EVENT, (event) => {
    const value = Number(event.detail);
    if (Number.isFinite(value)) setTabGain(value);
  }, true);

  // ---------------------------------------------------------------------
  // Sites whose own volume is kept in step with the tab's slider
  // ---------------------------------------------------------------------
  //
  // On most pages the tab gain is a separate stage the page never notices.
  // On the sites listed in sites.js the slider in Crosspoint is the player's
  // own slider instead. Which sites those are and how each player is read
  // and set is all in that file; here is only the talking to relay.js.

  const SYNC_REPORT = EVENT + '-page-volume';
  const SYNC_SET = EVENT + '-set-page-volume';
  /** What is reported while the site has no player on the page. */
  const GONE = JSON.stringify({ gone: true });
  /** How often the player is looked at when nothing else gave a reason to. */
  const LOOK_EVERY_MS = 2000;

  // An embedded player belongs to the page around it.
  const site = siteTable && window === window.top ? siteTable.siteFor(location.hostname) : null;

  if (site) {
    const player = site.player;
    const watched = new WeakSet();
    /** The last report sent; undefined until one has to be sent whatever it says. */
    let lastReport;

    const send = (report) => {
      if (report === lastReport) return;
      lastReport = report;
      // A string survives the trip between the two JavaScript worlds as is.
      document.dispatchEvent(new CustomEvent(SYNC_REPORT, { detail: report }));
    };

    const reportPageVolume = () => {
      let found;
      let state = null;
      try {
        found = player.find();
        if (found) {
          if (typeof player.watch === 'function' && !watched.has(found)) {
            watched.add(found);
            player.watch(found, reportSoon);
          }
          state = player.read(found);
        }
      } catch (error) {
        return; // The player changed under us; the next look tells the truth.
      }
      if (!found) {
        // No player (any more): the tab goes back to the separate stage, and
        // the volume of a player that is gone is not shown for this page.
        send(GONE);
        return;
      }
      if (!state || !Number.isFinite(state.volume)) return;
      // Players that store 32-bit numbers hand back 0.30000001 for 0.3.
      const volume = Math.round(Math.min(1, Math.max(0, state.volume)) * 1000) / 1000;
      // `playing` matters at volume 0: the browser stops calling a tab
      // "audible" once it is silent, so this is the only sign that the tab is
      // in use and should stay within reach.
      send(JSON.stringify({ volume, muted: state.muted === true, playing: state.playing === true }));
    };

    function reportSoon() {
      setTimeout(reportPageVolume, 0);
    }

    const reportAnew = () => {
      lastReport = undefined;
      reportPageVolume();
    };

    document.addEventListener(SYNC_SET, (event) => {
      const value = Number(event.detail);
      if (!Number.isFinite(value)) return;
      try {
        const found = player.find();
        if (found) player.write(found, Math.min(1, Math.max(0, value)));
      } catch (error) {
        // The player changed under us; the next report tells the truth.
      }
      // The app shows what it asked for; say what the player made of it.
      lastReport = undefined;
      setTimeout(reportPageVolume, 60);
    }, true);

    // A player's slider, its mute button and its keyboard shortcuts all end
    // in a volumechange on its media element.
    document.addEventListener('volumechange', reportPageVolume, true);
    for (const type of ['play', 'playing', 'pause', 'ended', 'emptied']) {
      document.addEventListener(type, reportSoon, true);
    }
    for (const type of player.events || []) {
      document.addEventListener(type, reportAnew, true);
    }
    document.addEventListener(READY_EVENT + '-relay', reportAnew, true);

    // Players appear late, pages are swapped without reloading, and not every
    // player says when something changed. An unchanged state is not sent.
    if (typeof setInterval === 'function') setInterval(reportPageVolume, LOOK_EVERY_MS);
  }

  // Tell relay.js we are listening, in case it got the gain before we existed.
  document.dispatchEvent(new CustomEvent(READY_EVENT));
})();
