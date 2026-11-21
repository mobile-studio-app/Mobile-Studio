// The agent sees and plays the running game: look_at_game (a local model is told what the
// screenshot shows; a cloud model is sent it) and game_input (keys, taps, the gamepad). The app
// and the model are faked.
scenario(async () => {
  const call = (name, args) => `<tool_call>\n<function=${name}>\n${Object.entries(args).map(([k, v]) => `<parameter=${k}>\n${v}\n</parameter>\n`).join('')}</function>\n</tool_call>`;
  const shot = btoa('JPEGDATA');
  const sent = [];
  const inputs = [];
  const described = [];
  let replies = [
    call('look_at_game', { question: 'Where is the player?' }),
    call('game_input', { action: 'key', key: 'Right Arrow', seconds: 0.5 }) + call('game_input', { action: 'tap', x: 400, y: 300 }),
    call('game_input', { action: 'key', key: 'Right Arrow', seconds: 0.5 }) + call('game_input', { action: 'gamepad', button: 'A', state: 'down' }),
    call('game_input', { action: 'fly' }),
    'The player moved right.',
  ];
  let model = 'qwen3.5-4b';
  mockNative((m) => {
    if (m.cmd === 'aiChatModels') return { selected: model, mode: 'edit', contextSize: 8192, kvBits: 8,
      models: [
        { id: 'qwen3.5-4b', name: 'Standard', detail: 'Qwen3.5 4B', ready: true, agent: true, reasoning: 'optional', vision: 'on', contexts: [{ tokens: 8192, bytes: 1e9, fits: true }] },
        { id: 'cloud:anthropic', name: 'claude', detail: '', ready: true, cloud: true, agent: true, reasoning: 'optional', vision: 'cloud', contexts: [{ tokens: 200000, bytes: 0, fits: true }] },
      ] };
    if (m.cmd === 'game' && m.op === 'look') return { image: shot, mime: 'image/jpeg', width: 800, height: 600 };
    if (m.cmd === 'game') { inputs.push(m.input); return { ok: true }; }
    if (m.cmd === 'aiDescribe') { described.push(m); return 'The player is a red square at the left, at about (0.1, 0.5).'; }
    if (m.cmd === 'aiChat') {
      sent.push(m);
      const answer = replies.shift() || 'Done.';
      setTimeout(() => window.duocode.onEvent({ name: 'aiChatDone', payload: { id: m.id, text: answer } }), 20);
      return true;
    }
    return undefined;
  });

  document.getElementById('chat-toggle').click();
  await until(() => document.getElementById('chat-mode').value === 'edit', 3000);
  const box = document.getElementById('chat-text');
  const ask = async (text, requests) => {
    box.value = text;
    box.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', bubbles: true }));
    await until(() => sent.length >= requests && document.getElementById('chat-send').textContent === 'Send', 6000);
  };
  await ask('Move the player right', 5);

  const system = sent[0].messages[0].content;
  check('the instructions describe the game tools', system.includes('look_at_game(') && system.includes('game_input(') && system.includes('release_all'));
  const results = (i) => (sent[i].messages.filter((x) => x.content.startsWith('Tool results')).pop() || {}).content || '';
  check('a local model is told what the screenshot shows, answering its question', described.length === 1 && described[0].question === 'Where is the player?'
    && described[0].image === shot && /The game is 800×600/.test(results(1)) && results(1).includes('red square'), results(1).slice(0, 300));
  check('a local model isn\'t sent the image', sent.every((m) => m.messages.every((x) => !x.images)));
  check('a key goes to the game as LÖVE names it, held as long as asked', JSON.stringify(inputs[0]) === JSON.stringify({ op: 'key', key: 'right', action: 'press', seconds: 0.5 }), JSON.stringify(inputs[0]));
  check('a tap goes at its point', inputs[1] && inputs[1].op === 'pointer' && inputs[1].x === 400 && inputs[1].y === 300 && inputs[1].action === 'tap');
  check('pressing the same key again isn\'t taken for going in circles', inputs.filter((i) => i.op === 'key').length === 2 && !/already made this exact call/.test(results(3)));
  check('a gamepad button can be held', inputs[3] && inputs[3].op === 'gamepad' && inputs[3].button === 'a' && inputs[3].action === 'down');
  check('an action that doesn\'t exist says which do', /no game_input action called fly: use key/.test(results(4)), results(4).slice(0, 200));
  check('the screenshot shows in its card', !!document.querySelector('.chat-shot'));

  // A cloud model is sent the newest screenshot itself, and only that one.
  model = 'cloud:anthropic';
  const select = document.getElementById('chat-model');
  select.value = 'cloud:anthropic';
  select.dispatchEvent(new Event('change'));
  replies = [call('look_at_game', {}), call('look_at_game', {}), 'Seen.'];
  const before = sent.length;
  await ask('Look again', before + 3);
  const withImages = sent[before + 2].messages.filter((x) => x.images);
  check('a cloud model is sent the screenshot', withImages.length === 1 && withImages[0].images[0] === shot && /The screenshot is attached/.test(withImages[0].content));
  check('only the newest one', sent[before + 2].messages.filter((x) => x.content.startsWith('Tool results') && /screenshot is attached/.test(x.content)).length === 2);
  check('and nothing was described for it', described.length === 1);
  const saved = Object.values(window.__chats || {})[0];
  check('saved chats keep the screenshot in its card, not twice', saved && saved.messages.every((x) => !x.images) && saved.cards.some((c) => c.image === shot));
});
