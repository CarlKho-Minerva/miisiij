// Ringtones and short sounds generated with Web Audio. No sound files.

let ctx: AudioContext | null = null;

function audio(): AudioContext | null {
  try {
    ctx ??= new AudioContext();
    if (ctx.state === "suspended") void ctx.resume();
    return ctx;
  } catch {
    return null;
  }
}

function tone(c: AudioContext, freqs: number[], start: number, dur: number, gain: number, dest: AudioNode) {
  const g = c.createGain();
  g.gain.setValueAtTime(0, start);
  g.gain.linearRampToValueAtTime(gain, start + 0.02);
  g.gain.setValueAtTime(gain, start + dur - 0.05);
  g.gain.linearRampToValueAtTime(0, start + dur);
  g.connect(dest);
  for (const f of freqs) {
    const o = c.createOscillator();
    o.type = "sine";
    o.frequency.value = f;
    o.connect(g);
    o.start(start);
    o.stop(start + dur + 0.01);
  }
}

/** A repeating pattern until stop() is called. */
function loop(pattern: (c: AudioContext, t0: number, out: AudioNode) => number): () => void {
  const c = audio();
  if (!c) return () => undefined;
  const out = c.createGain();
  out.connect(c.destination);
  let stopped = false;
  let next = c.currentTime + 0.05;
  const schedule = () => {
    if (stopped) return;
    while (next < c.currentTime + 2) next += pattern(c, next, out);
  };
  schedule();
  const timer = setInterval(schedule, 500);
  return () => {
    stopped = true;
    clearInterval(timer);
    out.gain.setValueAtTime(0, c.currentTime);
    setTimeout(() => out.disconnect(), 100);
  };
}

/** Incoming call: a soft two-note phrase, twice, then a pause. */
export function playRingtone(): () => void {
  return loop((c, t, out) => {
    tone(c, [659.25], t, 0.18, 0.18, out);
    tone(c, [880], t + 0.2, 0.28, 0.18, out);
    tone(c, [659.25], t + 0.7, 0.18, 0.18, out);
    tone(c, [880], t + 0.9, 0.28, 0.18, out);
    return 3.2;
  });
}

/** Outgoing call: a quiet ringback while the other side rings. */
export function playRingback(): () => void {
  return loop((c, t, out) => {
    tone(c, [440, 480], t, 1.2, 0.05, out);
    return 4;
  });
}

/** A short chime for a new message. */
export function playMessageSound() {
  const c = audio();
  if (!c) return;
  tone(c, [880], c.currentTime + 0.01, 0.12, 0.08, c.destination);
  tone(c, [1174.66], c.currentTime + 0.13, 0.16, 0.06, c.destination);
}

/** A one-second test tone through a chosen output device. */
export async function playTestTone(sinkId: string): Promise<void> {
  const c = new AudioContext();
  try {
    const anyCtx = c as AudioContext & { setSinkId?: (id: string) => Promise<void> };
    if (sinkId && anyCtx.setSinkId) await anyCtx.setSinkId(sinkId);
    tone(c, [523.25], c.currentTime + 0.05, 0.3, 0.2, c.destination);
    tone(c, [659.25], c.currentTime + 0.4, 0.3, 0.2, c.destination);
    tone(c, [783.99], c.currentTime + 0.75, 0.4, 0.2, c.destination);
    await new Promise((r) => setTimeout(r, 1300));
  } finally {
    await c.close();
  }
}

/** Two descending notes when a call ends. */
export function playHangupSound() {
  const c = audio();
  if (!c) return;
  tone(c, [587.33], c.currentTime + 0.01, 0.15, 0.08, c.destination);
  tone(c, [440], c.currentTime + 0.17, 0.25, 0.08, c.destination);
}
