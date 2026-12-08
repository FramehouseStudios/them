// Loaded only by the isolated Talk diagnostics integration test.
globalThis.fetch = async (input) => {
  const url = new URL(input instanceof Request ? input.url : input);
  if (url.origin !== "https://api.openai.com") throw new Error("Unexpected provider origin");
  const reply = process.env.TALK_PRIVACY_REPLY;
  switch (url.pathname) {
    case "/v1/audio/transcriptions":
      return Response.json({
        text: process.env.TALK_PRIVACY_TRANSCRIPT, language: "en",
        segments: [{ avg_logprob: -0.02, no_speech_prob: 0.001 }],
      });
    case "/v1/chat/completions":
      return Response.json({ choices: [{ message: { content: reply }, finish_reason: "stop" }] });
    case "/v1/responses":
      return Response.json({ status: "completed", output_text: reply,
        output: [{ type: "message", content: [{ type: "output_text", text: reply }] }] });
    case "/v1/audio/speech":
      return new Response(Buffer.concat([Buffer.from("ID3"), Buffer.alloc(2048)]), {
        headers: { "content-type": "audio/mpeg" },
      });
    default:
      throw new Error("Unexpected provider operation");
  }
};
