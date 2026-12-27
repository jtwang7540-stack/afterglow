// Saves what a new tab should look like before anything else has loaded.
chrome.runtime.onMessage.addListener((message, _sender, respond) => {
  if (message?.type !== 'remember') return;
  localStorage.look = message.look;
  try { localStorage.first = message.first; } catch { localStorage.removeItem('first'); }
  respond(true);
});
