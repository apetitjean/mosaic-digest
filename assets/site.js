document.querySelectorAll('.tabs button').forEach(function (b) {
  b.addEventListener('click', function () {
    document.querySelectorAll('.tabs button').forEach(function (x) { x.classList.toggle('on', x === b); });
    document.querySelectorAll('[data-lang]').forEach(function (g) { g.classList.toggle('show', g.dataset.lang === b.dataset.set); });
  });
});

// Lightbox: close (✕, Esc, click outside), previous / next (buttons, arrow keys, swipe)
(function () {
  var lb = document.getElementById('lb'), img = lb.querySelector('img'), cap = lb.querySelector('.cap');
  var items = [], i = 0, x0 = null;
  function show() {
    var a = items[i];
    lb.classList.remove('tall'); lb.scrollTop = 0;
    img.onload = function () { lb.classList.toggle('tall', img.naturalHeight > img.naturalWidth * 1.8); lb.scrollTop = 0; };
    img.src = a.href; img.alt = a.dataset.caption || '';
    cap.innerHTML = (items.length > 1 ? '<b>' + (i + 1) + ' / ' + items.length + '</b>' : '') + (a.dataset.caption || '');
    lb.querySelector('.prev').style.display = lb.querySelector('.next').style.display = items.length > 1 ? '' : 'none';
  }
  function open(a) {
    items = Array.prototype.slice.call(document.querySelectorAll('a.zoom[data-group="' + a.dataset.group + '"]'));
    i = items.indexOf(a); show();
    lb.classList.add('open'); document.body.classList.add('lb-on');
  }
  function close() { lb.classList.remove('open'); document.body.classList.remove('lb-on'); img.removeAttribute('src'); }
  function step(d) { i = (i + d + items.length) % items.length; show(); }
  document.querySelectorAll('a.zoom').forEach(function (a) {
    a.addEventListener('click', function (e) { e.preventDefault(); open(a); });
  });
  lb.querySelector('.x').addEventListener('click', close);
  lb.querySelector('.prev').addEventListener('click', function (e) { e.stopPropagation(); step(-1); });
  lb.querySelector('.next').addEventListener('click', function (e) { e.stopPropagation(); step(1); });
  lb.addEventListener('click', function (e) { if (e.target === lb || e.target === cap) close(); });
  document.addEventListener('keydown', function (e) {
    if (!lb.classList.contains('open')) return;
    if (e.key === 'Escape') close();
    else if (e.key === 'ArrowLeft') step(-1);
    else if (e.key === 'ArrowRight') step(1);
  });
  lb.addEventListener('touchstart', function (e) { x0 = e.touches[0].clientX; }, { passive: true });
  lb.addEventListener('touchend', function (e) {
    if (x0 === null) return;
    var dx = e.changedTouches[0].clientX - x0; x0 = null;
    if (Math.abs(dx) > 50) step(dx < 0 ? 1 : -1);
  });
})();

// Language switcher: open the other language at the section being read
(function () {
  document.querySelectorAll('.lang a[hreflang]').forEach(function (a) {
    a.addEventListener('click', function () {
      var cur = '';
      document.querySelectorAll('section[id]').forEach(function (s) {
        if (s.getBoundingClientRect().top <= 140) cur = s.id;
      });
      a.href = a.getAttribute('href').split('#')[0] + (cur ? '#' + cur : '');
    });
  });
})();

// Hero: hide the "scroll" hint once the reader scrolls the newsletter
(function () {
  var v = document.querySelector('.mail .viewport');
  if (!v) return;
  v.addEventListener('scroll', function () { v.parentNode.classList.toggle('scrolled', v.scrollTop > 40); }, { passive: true });
})();