import fs from "node:fs";
import { setTimeout } from "node:timers/promises";

const page = process.env.PAGE_TEST_SCREENPLAY;
let synthesisAttempts = 0;

const recoveryAudio = fs.readFileSync(new URL("../../response.mp3", import.meta.url));

globalThis.fetch = async (input, options) => {
  const url = String(input?.url || input);
  if (url === "https://api.openai.com/v1/audio/transcriptions") {
    const name = options.body.get("file").name;
    console.log(`[fixture] transcribed ${name}`);
    const transcripts = {
      "opening.wav": "Write a scene about Mara meeting Vale in a diner at night.",
      "direct-screenplay.wav": "Write a screenplay about two couriers racing the tide.",
      "withdraw-screenplay.wav": "Write a screenplay about two couriers but don't write the screenplay yet.",
      "story-format.wav": "Write this story in screenplay format. Mara meets Vale in a diner.",
      "scene-with-task.wav": "Write a scene where Mara tells Vale to remind me to go ahead with the pickup.",
      "scene-with-names.wav": "Write a scene where the courier says: call me Quinn. Call you Alder. Remember that Vale is my brother.",
      "advice.wav": "How would you write the opening scene?",
      "withdraw-next-page.wav": "Write the next page. Wait, do not write the next page yet.",
      "unpunctuated-withdrawal.wav": "Write a scene about Mara don't write it yet",
      "unpunctuated-never-mind.wav": "Write a scene about Mara never mind",
      "withdrawn.wav": "Write the opening scene, but don't write it yet.",
      "quoted.wav": "Mara says, ‘Write a scene about the launch.’",
      "hypothetical.wav": "Would you write a scene if I asked you to?",
    };
    if (transcripts[name]) return Response.json({ text: transcripts[name] });
    if (name === "low-confidence.wav") {
      return Response.json({
        text: "Write the opening scene.",
        words: [{ confidence: 0.1 }, { confidence: 0.1 }],
      });
    }
    return Response.json({ text: "Write the opening scene for my screenplay. Mara meets Vale in a diner at night." });
  }
  if (url === "https://api.openai.com/v1/audio/speech") {
    if (JSON.parse(options.body).input.startsWith("INT. DINER")) {
      console.log("[fixture] verified page reached synthesis");
      synthesisAttempts += 1;
      if (synthesisAttempts === 3) {
        for (let attempt = 0; attempt < 250; attempt += 1) {
          if (fs.existsSync(process.env.PAGE_TEST_CANCEL_RELEASE_FILE)) break;
          await setTimeout(20);
        }
      }
      throw new TypeError("Fixture speech transport failed.");
    }
    return new Response(recoveryAudio, { headers: { "content-type": "audio/mpeg" } });
  }
  if (url === "https://api.openai.com/v1/chat/completions" || url === "https://api.openai.com/v1/responses") {
    console.log("[fixture] reached generation");
    const conversational = ["How would you write", "don't write it yet", "Mara never mind", "Mara says,", "if I asked you to"];
    const reply = conversational.some((phrase) => options.body.includes(phrase))
      ? "Let the audience learn what Mara wants through what she does."
      : page;
    const payload = {
      choices: [{ message: { content: reply } }],
      output: [{ type: "message", role: "assistant", content: [{ type: "output_text", text: reply }] }],
      usage: { completion_tokens: 123, output_tokens: 123 },
    };
    return Response.json(payload);
  }
  throw new Error("Unexpected outbound request in the page-audio fixture.");
};
