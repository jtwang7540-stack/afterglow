// Runs before the first paint, so a new tab opens already wearing the current
// song's colors and scene instead of a plain placeholder.
(() => {
  if (localStorage.enabled === 'false') return;
  let look = null;
  try { look = JSON.parse(localStorage.look || 'null'); } catch { return; }
  if (!look) return;
  const root = document.documentElement.style;
  for (const [name, value] of Object.entries(look)) root.setProperty(`--${name}`, value);
  if (localStorage.first) root.setProperty('--first', `url("${localStorage.first}")`);
  document.getElementById('plain').media = 'not all';
  document.getElementById('themed').media = 'all';
  // Only the scene at first. newtab.js brings the contents in over it.
  document.documentElement.classList.add('arriving');
  setTimeout(() => document.documentElement.classList.remove('arriving'), 1500);
})();
