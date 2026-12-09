// TodayFlow site: the hero demo and the step-to-video links. No dependencies.
(() => {
  // ---- Step time chips: jump the page's video to that step.
  document.querySelectorAll('.stamp[data-seek]').forEach((chip) => {
    chip.addEventListener('click', () => {
      const video = document.querySelector(`video[data-clip="${chip.dataset.for}"]`);
      if (!video) return;
      const go = () => { video.currentTime = Number(chip.dataset.seek) + 0.05; video.play().catch(() => {}); };
      if (video.readyState >= 1) go(); else { video.addEventListener('loadedmetadata', go, { once: true }); video.load(); }
      video.scrollIntoView({ block: 'nearest', behavior: 'smooth' });
    });
  });
  // Highlight the step the video is on.
  document.querySelectorAll('video[data-clip]').forEach((video) => {
    const chips = [...document.querySelectorAll(`.stamp[data-for="${video.dataset.clip}"]`)];
    if (!chips.length) return;
    video.addEventListener('timeupdate', () => {
      let current = null;
      for (const chip of chips) if (video.currentTime >= Number(chip.dataset.seek)) current = chip;
      chips.forEach((chip) => chip.closest('li').classList.toggle('now', chip === current));
    });
  });

  // ---- Hero demo: drop a thing on Today, tick it off.
  const demo = document.getElementById('demo');
  if (!demo) return;
  const rows = demo.querySelector('#demo-rows');
  const count = demo.querySelector('#demo-count');
  const ring = demo.querySelector('#demo-ring');
  const done = demo.querySelector('#demo-done');
  const hint = demo.querySelector('#demo-hint');
  const start = rows.innerHTML;
  const touch = window.matchMedia('(pointer: coarse)').matches;
  const invite = `Try it: ${touch ? 'tap' : 'click'} something to drop it on Today.`;
  hint.textContent = invite;
  const made = {
    chat: { p: 2, title: 'Send Q4 deck and book the room', meta: 'Due Friday, from a chat message',
            todos: ['Send the Q4 deck', 'Book the room', 'Invite Maria'] },
    mail: { p: 1, title: 'Sign vendor contract', meta: 'Due Thursday. Summary: final version, sign and return.' },
    link: { p: 3, title: 'Budget 2027', meta: 'Today, SharePoint folder attached' },
  };
  const update = () => {
    const all = rows.querySelectorAll('.row').length;
    const finished = rows.querySelectorAll('.row.done').length;
    count.textContent = `${finished}/${all} done`;
    ring.style.setProperty('--pct', all ? Math.round((finished / all) * 100) : 0);
    const everything = finished === all && !demo.querySelector('.src:not(.used)');
    done.hidden = !everything;
    if (everything) done.innerHTML = 'All done for today. <button type="button" id="demo-reset">Start over</button>';
  };
  const addRow = (key) => {
    const t = made[key];
    const li = document.createElement('li');
    li.className = 'row row--new';
    li.dataset.p = t.p;
    const todos = t.todos ? `<ul class="row-todos">${t.todos.map((x) => `<li>${x}</li>`).join('')}</ul>` : '';
    li.innerHTML = `<button class="check" type="button" aria-label="Complete ${t.title}"></button><span class="pill">P${t.p}</span>` +
      `<span class="row-main"><span class="row-title">${t.title}</span><span class="row-meta">${t.meta}</span>${todos}</span>`;
    rows.prepend(li);
  };
  demo.addEventListener('click', (event) => {
    const src = event.target.closest('.src');
    if (src && !src.classList.contains('used')) {
      src.classList.add('used');
      src.setAttribute('aria-disabled', 'true');
      addRow(src.dataset.src);
      hint.textContent = demo.querySelector('.src:not(.used)') ? 'Now another. Or tick a task off.' : 'Now tick them off.';
      update();
      return;
    }
    const check = event.target.closest('.check');
    if (check) {
      check.closest('.row').classList.toggle('done');
      update();
      return;
    }
    if (event.target.id === 'demo-reset') {
      rows.innerHTML = start;
      demo.querySelectorAll('.src').forEach((s) => { s.classList.remove('used'); s.removeAttribute('aria-disabled'); });
      hint.textContent = invite;
      update();
    }
  });
  update();
})();
