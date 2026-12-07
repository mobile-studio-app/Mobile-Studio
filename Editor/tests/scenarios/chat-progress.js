// Before an on-device model writes, the pending answer says what it's doing (loading it, reading
// the prompt) instead of a bare "Thinking…". While an answer streams, the log keeps to its end only
// until the user scrolls up to read; their next message takes it back to the end. The model is faked.
scenario(async () => {
  let current = null;
  const emit = (name, payload) => window.duocode.onEvent({ name, payload: { id: current, ...payload } });
  mockNative((m) => {
    if (m.cmd === 'aiChatModels') return { selected: 'qwen3.5-4b', mode: 'ask', thinking: false, contextSize: 6144, kvBits: 8,
      models: [{ id: 'qwen3.5-4b', name: 'Standard', detail: 'Qwen3.5 4B', ready: true, agent: true, subagent: true, reasoning: 'optional', tier: 'Standard',
        contexts: [{ tokens: 8192, bytes: 1e9, fits: true }] }] };
    if (m.cmd === 'aiChat') { current = m.id; return true; }
    return undefined;
  });

  document.getElementById('chat-toggle').click();
  await until(() => document.getElementById('chat-mode'), 3000);
  const box = document.getElementById('chat-text');
  const send = (text) => { box.value = text; box.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true })); };
  const live = () => (document.getElementById('chat-live') || {}).textContent || '';
  const log = document.getElementById('chat-log');

  send('Explain the project');
  await until(() => current, 3000);
  check('waiting at first', /Thinking…/.test(live()), live());
  emit('aiChatProgress', { phase: 'loading' });
  await until(() => /Loading the model/.test(live()), 2000);
  check('says when the model is loading', /Loading the model…/.test(live()), live());
  emit('aiChatProgress', { phase: 'reading', read: 1024, total: 2048 });
  await until(() => /Reading/.test(live()), 2000);
  check('says how far through the prompt it is', /Reading… 50%/.test(live()), live());

  // A long answer streams in: the log follows it.
  let text = '';
  const more = async (lines) => {
    for (let i = 0; i < lines; i++) text += `Line ${text.split('\n').length} of the answer.\n\n`;
    emit('aiChatText', { text });
    await new Promise((r) => setTimeout(r, 60));
  };
  await more(80);
  const atEnd = () => log.scrollHeight - log.scrollTop - log.clientHeight < 48;
  check('the progress gives way to the answer', /Line 1 of the answer/.test(live()) && !/Reading/.test(live()));
  check('the log follows the answer', atEnd(), `${log.scrollTop} of ${log.scrollHeight - log.clientHeight}`);

  // The user scrolls up to read: more text doesn't pull them back down.
  log.scrollTop = 100;
  log.dispatchEvent(new Event('scroll'));
  await more(40);
  check('scrolling up stops it following', log.scrollTop === 100, `scrollTop ${log.scrollTop}`);

  // Back at the end, it follows again.
  log.scrollTop = log.scrollHeight;
  log.dispatchEvent(new Event('scroll'));
  await more(40);
  check('scrolling back to the end follows again', atEnd(), `${log.scrollTop} of ${log.scrollHeight - log.clientHeight}`);

  emit('aiChatDone', { text, dropped: 0 });
  await until(() => document.getElementById('chat-send').textContent === 'Send', 3000);

  // Scrolled up when the next question goes: back to the end for it.
  log.scrollTop = 0;
  log.dispatchEvent(new Event('scroll'));
  current = null;
  send('And the tests?');
  await until(() => current, 3000);
  await new Promise((r) => setTimeout(r, 60));
  check('your own message goes back to the end', atEnd(), `${log.scrollTop} of ${log.scrollHeight - log.clientHeight}`);
  emit('aiChatDone', { text: 'They pass.', dropped: 0 });
});
