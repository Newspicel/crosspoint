// Crosspoint: the sites whose own player is kept in step with the tab's slider.
//
// On most pages a tab's volume is a separate stage the page never notices
// (page.js). That cannot be turned into "the page's own slider" in general: a
// player owns its volume and overrides what is set from outside. Where a
// player offers a dependable way to set its volume, the two are synced
// instead: the slider in Crosspoint is the player's slider, moving either one
// moves the other.
//
// This file is the one place that knows those sites. Adding a site is one
// entry in SITES below; removing its entry takes it out again, and the tab
// volume falls back to the separate stage.
//
// It is loaded in front of page.js, which reads and sets the players, and by
// background.js, which needs to know whether an address belongs to a synced
// site. relay.js gets that from the background: the browser runs a file once
// per frame, so the manifest cannot list this one for relay.js's world too.
(() => {
  'use strict';

  const NAME = '__crosspoint_sites_786a961a2be057e38ca51e90';

  // ---------------------------------------------------------------------
  // Kinds of players
  // ---------------------------------------------------------------------
  //
  // A player is what page.js talks to. It runs in the page's own JavaScript
  // world, in the top frame of the site:
  //
  //   find()                the player as it is on the page right now, or null.
  //                         Called often; null means "nothing to sync", and
  //                         the tab uses the separate stage.
  //   read(found)           { volume: 0...1, muted, playing } as the site's own
  //                         slider shows it.
  //   write(found, volume)  sets it, 0...1; a volume above 0 also unmutes.
  //   watch(found, changed) optional: tell `changed` when the volume or the
  //                         playing state changes. For players that do not
  //                         show it through events of a media element.
  //                         Called once per `found`, so find() has to return
  //                         the same object while the player stays the same.
  //   events                optional: names of events on `document` after
  //                         which the player is worth another look.
  //
  // Any of them may throw; page.js treats that as "not now".

  function all(root, selector) {
    try {
      return Array.from(root.querySelectorAll(selector));
    } catch (error) {
      return [];
    }
  }

  function isPlaying(element) {
    return element.paused === false && element.ended !== true;
  }

  /**
   * A player built around an <audio>/<video> element.
   *
   *   within    selector of the player's container (default: the whole page)
   *   media     selector of the element inside it (default: `video`)
   *   input     selector of the player's own volume slider inside it, an
   *             <input type="range">. Give it where the player does not
   *             follow its element: the volume is then set by moving that
   *             slider, the way the user would. Without it the volume is set
   *             on the element, which is enough where the player follows it.
   *   toSite, fromSite
   *             where the player's slider is not the element's volume but a
   *             curve of it: slider position to element volume, and back.
   *
   * The volume is always read from the element, which is what is heard.
   */
  function mediaElement({ within, media = 'video', input, toSite, fromSite } = {}) {
    return {
      find() {
        let waiting = null;
        for (const root of within ? all(document, within) : [document]) {
          const elements = all(root, media);
          const element = elements.find(isPlaying) || elements[0];
          if (!element) continue;
          const control = input ? root.querySelector(input) : null;
          if (input && !control) continue;
          const found = { element, control };
          // Of several players on a page, the one that plays.
          if (isPlaying(element)) return found;
          waiting = waiting || found;
        }
        return waiting;
      },
      read({ element }) {
        const volume = element.volume;
        return {
          volume: fromSite ? fromSite(volume) : volume,
          muted: element.muted === true,
          playing: isPlaying(element),
        };
      },
      write({ element, control }, volume) {
        if (control) {
          moveSlider(control, volume);
          return;
        }
        if (volume > 0 && element.muted) element.muted = false;
        element.volume = toSite ? toSite(volume) : volume;
      },
    };
  }

  /** Sets an <input type="range"> so that the page's own code takes notice. */
  function moveSlider(control, volume) {
    const min = Number(control.min) || 0;
    const max = Number(control.max) > min ? Number(control.max) : 100;
    const value = String(Math.round((min + volume * (max - min)) * 1000) / 1000);
    // Frameworks replace `value` on the element itself to notice their own
    // writes; the original one on the prototype is what a user's drag ends in.
    const InputElement = globalThis.HTMLInputElement;
    const descriptor = InputElement && Object.getOwnPropertyDescriptor(InputElement.prototype, 'value');
    if (descriptor && descriptor.set && control instanceof InputElement) descriptor.set.call(control, value);
    else control.value = value;
    control.dispatchEvent(new Event('input', { bubbles: true }));
    control.dispatchEvent(new Event('change', { bubbles: true }));
  }

  /** YouTube's player element has getVolume/setVolume/isMuted/unMute, 0...100. */
  function youtubeElement() {
    const player = document.getElementById('movie_player');
    return player && typeof player.getVolume === 'function' && typeof player.setVolume === 'function'
      ? player
      : null;
  }

  function youtubePlays(player) {
    // 1 = playing, 3 = buffering.
    const state = typeof player.getPlayerState === 'function' ? player.getPlayerState() : -1;
    return state === 1 || state === 3;
  }

  function youtubeMuted(player) {
    return typeof player.isMuted === 'function' && player.isMuted() === true;
  }

  const youtube = {
    find: youtubeElement,
    read(player) {
      return { volume: player.getVolume() / 100, muted: youtubeMuted(player), playing: youtubePlays(player) };
    },
    write(player, volume) {
      if (volume > 0 && youtubeMuted(player) && typeof player.unMute === 'function') player.unMute();
      player.setVolume(Math.round(volume * 100));
    },
    // YouTube swaps pages without reloading.
    events: ['yt-navigate-finish'],
  };

  // YouTube Music has the same player element, but its volume belongs to the
  // player bar: the bar's slider sets the element on a curve of its own, and
  // a volume set on the element directly leaves the slider behind.
  let youtubeMusicFound = null;
  const youtubeMusic = {
    find() {
      const player = youtubeElement();
      const bar = document.querySelector('ytmusic-player-bar');
      if (!player || !bar || typeof bar.updateVolume !== 'function') return null;
      if (!youtubeMusicFound || youtubeMusicFound.player !== player || youtubeMusicFound.bar !== bar) {
        youtubeMusicFound = { player, bar };
      }
      return youtubeMusicFound;
    },
    read({ player, bar }) {
      return { volume: Number(bar.volume) / 100, muted: youtubeMuted(player), playing: youtubePlays(player) };
    },
    write({ bar }, volume) {
      bar.updateVolume(Math.round(volume * 100)); // Unmutes by itself.
    },
    events: ['yt-navigate-finish'],
  };

  // Apple's web players are built on MusicKit, whose instance has a volume
  // and events of its own. Muting there is volume 0.
  const musicKit = {
    find() {
      const kit = globalThis.MusicKit;
      const instance = kit && typeof kit.getInstance === 'function' ? kit.getInstance() : null;
      return instance && typeof instance.volume === 'number' ? instance : null;
    },
    read(instance) {
      const states = globalThis.MusicKit.PlaybackStates || {};
      const state = instance.playbackState;
      const busy = typeof state === 'number' && [states.seeking, states.waiting, states.stalled].includes(state);
      return { volume: instance.volume, muted: false, playing: instance.isPlaying === true || busy };
    },
    write(instance, volume) {
      instance.volume = volume;
    },
    watch(instance, changed) {
      instance.addEventListener('playbackVolumeDidChange', changed);
      instance.addEventListener('playbackStateDidChange', changed);
    },
  };

  // ---------------------------------------------------------------------
  // The sites
  // ---------------------------------------------------------------------
  //
  // `hosts` are domains; each stands for itself and everything below it
  // (`youtube.com` covers `www.youtube.com`). The first entry that fits wins,
  // so a site that lives below another one comes first.
  //
  // What makes a site fit for this list: its player can be found from the
  // page, it takes a volume from outside and keeps it, and its own slider
  // follows. A site whose player sits in a frame from another address cannot
  // be synced; only the top frame speaks for a tab.

  const SITES = [
    { name: 'YouTube Music', hosts: ['music.youtube.com'], player: youtubeMusic },
    { name: 'YouTube', hosts: ['youtube.com'], player: youtube },
    {
      // The player keeps its own volume and resets its <video> to it, so the
      // volume goes through the player's slider.
      name: 'Twitch',
      hosts: ['twitch.tv'],
      player: mediaElement({
        within: '[data-a-target="video-player"]',
        input: '[data-a-target="player-volume-slider"]',
      }),
    },
    {
      // The player follows its <video>; its slider shows the square root of
      // the element's volume.
      name: 'Vimeo',
      hosts: ['vimeo.com'],
      player: mediaElement({
        within: '.vp-video',
        toSite: (position) => position * position,
        fromSite: Math.sqrt,
      }),
    },
    { name: 'Apple Music', hosts: ['music.apple.com'], player: musicKit },
    { name: 'Apple Podcasts', hosts: ['podcasts.apple.com'], player: musicKit },
  ];

  /** The entry for a host name, or null if that site is not synced. */
  function siteFor(hostname) {
    if (typeof hostname !== 'string' || hostname === '') return null;
    const name = hostname.toLowerCase();
    for (const site of SITES) {
      if (site.hosts.some((host) => name === host || name.endsWith('.' + host))) return site;
    }
    return null;
  }

  // Not a plain global: in the page's world that would be the page's too.
  // page.js takes it away again as soon as it has read it.
  Object.defineProperty(globalThis, NAME, { value: { siteFor }, configurable: true });
})();
