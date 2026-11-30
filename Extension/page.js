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
  // That cannot be turned into "the page's own slider" in general: a player
  // owns its volume and overrides what is set from outside. Where a player
  // offers a way to set its volume properly, the two are synced instead:
  // the slider in Crosspoint is the player's slider. YouTube is one of
  // those; its player element has getVolume/setVolume/isMuted/unMute.

  const SYNC_REPORT = EVENT + '-page-volume';
  const SYNC_SET = EVENT + '-set-page-volume';

  function syncedPlayer() {
    if (window !== window.top) return null; // An embedded player belongs to the page around it.
    if (!/(^|\.)youtube\.com$/.test(location.hostname)) return null;
    const player = document.getElementById('movie_player');
    return player && typeof player.getVolume === 'function' && typeof player.setVolume === 'function'
      ? player
      : null;
  }

  let lastReport = null;

  function reportPageVolume() {
    const player = syncedPlayer();
    if (!player) return;
    let volume;
    let muted = false;
    let playing = false;
    try {
      volume = player.getVolume() / 100;
      muted = typeof player.isMuted === 'function' && player.isMuted() === true;
      // 1 = playing, 3 = buffering. The browser stops calling a tab
      // "audible" once it is silent, so at volume 0 this is the only sign
      // that the tab is in use and should stay within reach.
      const state = typeof player.getPlayerState === 'function' ? player.getPlayerState() : -1;
      playing = state === 1 || state === 3;
    } catch (error) {
      return;
    }
    if (!Number.isFinite(volume)) return;
    volume = Math.min(1, Math.max(0, volume));
    const report = JSON.stringify({ volume, muted, playing });
    if (report === lastReport) return;
    lastReport = report;
    // A string survives the trip between the two JavaScript worlds as is.
    document.dispatchEvent(new CustomEvent(SYNC_REPORT, { detail: report }));
  }

  document.addEventListener(SYNC_SET, (event) => {
    const value = Number(event.detail);
    const player = syncedPlayer();
    if (!player || !Number.isFinite(value)) return;
    try {
      const volume = Math.min(1, Math.max(0, value));
      if (volume > 0 && typeof player.isMuted === 'function' && player.isMuted() && typeof player.unMute === 'function') {
        player.unMute();
      }
      player.setVolume(Math.round(volume * 100));
    } catch (error) {
      // The player changed under us; the next report tells the truth.
    }
    lastReport = null;
    setTimeout(reportPageVolume, 60);
  }, true);

  // The player's slider, its mute button and its keyboard shortcuts all end
  // in a volumechange on the video element.
  document.addEventListener('volumechange', reportPageVolume, true);
  // The player appears late, and YouTube swaps pages without reloading.
  for (const type of ['play', 'playing', 'pause', 'ended']) {
    document.addEventListener(type, () => setTimeout(reportPageVolume, 0), true);
  }
  document.addEventListener('yt-navigate-finish', () => {
    lastReport = null;
    reportPageVolume();
  }, true);
  document.addEventListener(READY_EVENT + '-relay', () => {
    lastReport = null;
    reportPageVolume();
  }, true);

  // Tell relay.js we are listening, in case it got the gain before we existed.
  document.dispatchEvent(new CustomEvent(READY_EVENT));
})();
