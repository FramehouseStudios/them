function trimToString(v) {
  return v === null || v === undefined ? "" : String(v).trim();
}

export function clampTtlSeconds(requested, fallback = 60, min = 30, max = 300) {
  const n = Math.floor(Number(requested) || 0);
  if (!Number.isFinite(n) || n <= 0) return fallback;
  return Math.max(min, Math.min(max, n));
}

export function createSessionConfigBuilder({ defaultModel, defaultVoice, defaultInputTranscriptionModel }) {
  return function buildSessionConfig({ model, voice, instructions } = {}) {
    const session = {
      type: "realtime",
      model: trimToString(model) || defaultModel,
      audio: {
        input: {
          turn_detection: {
            type: "server_vad",
            threshold: 0.45,
            prefix_padding_ms: 300,
            silence_duration_ms: 360,
            create_response: true,
            interrupt_response: true,
          },
        },
        output: {
          voice: trimToString(voice) || defaultVoice,
        },
      },
    };
    if (defaultInputTranscriptionModel) {
      session.audio.input.transcription = { model: defaultInputTranscriptionModel };
    }
    const trimmedInstructions = trimToString(instructions);
    if (trimmedInstructions) session.instructions = trimmedInstructions;
    return session;
  };
}
