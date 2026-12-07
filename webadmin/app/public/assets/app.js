// LockdIn admin-panel. Indlaeses i <head>, saa temaet er sat foer siden tegnes.
// Ingen inline-scripts: Content-Security-Policy tillader kun filer herfra.
(function () {
  var KEY = 'lockdin-theme';
  var root = document.documentElement;
  try {
    var saved = localStorage.getItem(KEY);
    if (saved) root.setAttribute('data-theme', saved);
  } catch (e) { /* privat vindue o.l. - lyst tema */ }

  document.addEventListener('click', function (ev) {
    // Lyst/moerkt tema
    var toggle = ev.target.closest('[data-toggle-theme]');
    if (toggle) {
      ev.preventDefault();
      var next = root.getAttribute('data-theme') === 'dark' ? 'light' : 'dark';
      root.setAttribute('data-theme', next);
      try { localStorage.setItem(KEY, next); } catch (e) {}
      return;
    }
    // Bekraeftelse paa farlige knapper: <button data-confirm="...">
    var btn = ev.target.closest('[data-confirm]');
    if (btn && !window.confirm(btn.getAttribute('data-confirm'))) {
      ev.preventDefault();
    }
  });

  // Profil: vis hvilke doere den valgte rolle giver adgang til
  document.addEventListener('change', function (ev) {
    if (!ev.target.matches('[data-role-doors]')) return;
    var opt = ev.target.selectedOptions[0];
    var help = ev.target.parentNode.querySelector('[data-role-doors-help]');
    if (help) help.textContent = opt && opt.dataset.doors ? 'Adgang: ' + opt.dataset.doors : '';
  });

  // Supportsiden: kamerabillede fra doeren. Uden JS virker knappen stadig
  // (almindelig POST til snapshot.php); med JS hentes billedet uden genindlaesning.
  document.addEventListener('DOMContentLoaded', function () {
    var cam = document.querySelector('[data-snapshot]');
    var form = document.querySelector('[data-snapshot-form]');
    if (!cam || !form) return;
    var img = cam.querySelector('[data-snapshot-img]');
    var msg = cam.querySelector('[data-snapshot-status]');
    var time = cam.querySelector('[data-snapshot-time]');
    var btn = form.querySelector('[data-snapshot-take]');
    var live = form.querySelector('[data-snapshot-live]');
    var LIVE_MS = 2 * 60 * 1000, WAIT_MS = 12000;
    var busy = false, liveUntil = 0, liveErrors = 0;
    live.checked = false;   // browseren husker fluebenet ved genindlaesning - Live koerer ikke dér
    var json = { headers: { Accept: 'application/json' }, credentials: 'same-origin' };

    function say(text) {
      msg.textContent = text;
      msg.hidden = !text;
      msg.classList.toggle('li-cam-overlay', !img.hidden);
    }
    function setLive(on) {
      live.checked = on;
      time.classList.toggle('li-cam-is-live', on);
    }
    function done(error) {
      busy = false;
      btn.disabled = false;
      if (error) {
        say(error);
        // Live taaler enkelte fejl (fx "kameraet er optaget" under et kortforsoeg)
        if (!live.checked || ++liveErrors >= 3) { setLive(false); return; }
      } else {
        liveErrors = 0;
      }
      if (!live.checked) return;
      if (Date.now() < liveUntil) setTimeout(take, 1000);   // doeren tager hoejst 1 pr. sek.
      else { setLive(false); say('Live stoppet efter 2 min.'); }
    }
    function poll(id, deadline) {
      fetch('snapshot.php?id=' + id, json).then(function (r) { return r.json(); }).then(function (d) {
        if (d.status === 'ok') {
          var next = new Image();
          next.onload = function () {
            img.src = next.src;
            img.hidden = false;
            time.textContent = d.taken_at || '';
            // Blink klokkeslaettet, saa et nyt billede kan ses, selv om motivet er ens
            time.classList.remove('li-cam-flash');
            void time.offsetWidth;
            time.classList.add('li-cam-flash');
            say('');
            done();
          };
          next.onerror = function () { done('Billedet kunne ikke vises.'); };
          next.src = 'snapshot.php?raw=1&id=' + id;
        } else if (d.status === 'pending' && Date.now() < deadline) {
          setTimeout(function () { poll(id, deadline); }, 400);
        } else {
          done(d.message || 'Døren svarede ikke – er den offline?');
        }
      }).catch(function () { done('Forbindelsen til panelet fejlede – er du stadig logget ind?'); });
    }
    function take() {
      if (busy) return;
      busy = true;
      btn.disabled = true;
      if (img.hidden) say('Henter billede …');
      fetch(form.action, { method: 'POST', body: new FormData(form), headers: json.headers, credentials: 'same-origin' })
        .then(function (r) { return r.json(); })
        .then(function (d) { if (d.id) poll(d.id, Date.now() + WAIT_MS); else done(d.message || 'Kunne ikke bestille billede.'); })
        .catch(function () { done('Kunne ikke bestille billede.'); });
    }
    form.addEventListener('submit', function (ev) { ev.preventDefault(); take(); });
    live.addEventListener('change', function () {
      setLive(live.checked);
      if (live.checked) { liveUntil = Date.now() + LIVE_MS; liveErrors = 0; take(); }
    });
    if (cam.dataset.pending) {   // efter POST uden JS-fetch (fx genindlaest side)
      busy = true;
      btn.disabled = true;
      poll(cam.dataset.pending, Date.now() + WAIT_MS);
    }
  });

  // Ansigtsbilleder: mindst/hoejst N filer (serveren tjekker det ogsaa)
  document.addEventListener('change', function (ev) {
    var input = ev.target;
    if (!input.matches('[data-min-files]')) return;
    var n = input.files.length;
    var min = +input.dataset.minFiles, max = +input.dataset.maxFiles;
    var msg = n < min ? 'Vælg mindst ' + min + ' billeder (' + n + ' valgt).'
            : n > max ? 'Højst ' + max + ' billeder ad gangen (' + n + ' valgt).' : '';
    input.setCustomValidity(msg);
    var help = input.parentNode.querySelector('[data-files-help]');
    if (help) help.textContent = msg || n + ' billeder valgt.';
  });
})();
