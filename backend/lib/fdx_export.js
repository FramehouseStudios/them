// T-fdx-export-endpoint — pure Final Draft XML (FDX) serializer.
//
// Companion to T-fountain-export-endpoint. Takes the same canonical
// screenplay shape and produces an FDX 5 / Final Draft 12-compatible
// XML document. Industry-standard format the comp matchers + most
// screenwriting tools consume.
//
// Same input shape as the Fountain exporter:
//
//   {
//     title?: { title, credit?, author?, source?, draftDate?, contact?, notes? },
//     scenes: [
//       {
//         heading?: string,
//         lines: [
//           { kind: "action", text },
//           { kind: "character", name, parenthetical?, dialogue: string|string[] },
//           { kind: "transition", text, forced?: boolean },
//           { kind: "centered", text },
//           { kind: "lyrics", text },
//           { kind: "section", level?, text },     // emitted as <Paragraph Type="General">
//           { kind: "synopsis", text },            // emitted as <Paragraph Type="General">
//           { kind: "blank" }
//         ]
//       }
//     ]
//   }
//
// Pure: same input → same output, byte-for-byte. No I/O, no LLM.
//
// FDX reference shape (Final Draft 5/12):
//
//   <?xml version="1.0" encoding="UTF-8" standalone="no" ?>
//   <FinalDraft DocumentType="Script" Template="No" Version="5">
//     <Content>
//       <Paragraph Type="Scene Heading"><Text>INT. KITCHEN - NIGHT</Text></Paragraph>
//       <Paragraph Type="Action"><Text>She walks in.</Text></Paragraph>
//       <Paragraph Type="Character"><Text>JUNE</Text></Paragraph>
//       <Paragraph Type="Parenthetical"><Text>(whispering)</Text></Paragraph>
//       <Paragraph Type="Dialogue"><Text>Hello.</Text></Paragraph>
//       <Paragraph Type="Transition"><Text>CUT TO:</Text></Paragraph>
//     </Content>
//     <TitlePage>
//       <Content>
//         <Paragraph Alignment="Center"><Text>Title</Text></Paragraph>
//       </Content>
//     </TitlePage>
//   </FinalDraft>

import { isFountainPageBreak } from "./fountain_page_breaks.js";

const XML_HEADER = '<?xml version="1.0" encoding="UTF-8" standalone="no" ?>';
const FD_OPEN = '<FinalDraft DocumentType="Script" Template="No" Version="5">';
const FD_CLOSE = '</FinalDraft>';

function trim(v) {
  return v === null || v === undefined ? "" : String(v).trim();
}

function escapeXml(s) {
  if (typeof s !== "string") return "";
  return s
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&apos;");
}

function paragraph(type, text, attrs = {}, encodeText = value => escapeXml(trim(value))) {
  if (!trim(text)) return "";
  const attrStr = Object.entries(attrs)
    .map(([k, v]) => ` ${k}="${escapeXml(String(v))}"`)
    .join("");
  return `<Paragraph Type="${type}"${attrStr}><Text>${encodeText(text)}</Text></Paragraph>`;
}

// A Fountain hard break belongs to the next printable paragraph, even when
// that paragraph starts a new scene. Keep the state within one document.
function createFDXBodyParagraph(encodeText) {
  let hasContent = false;
  let startNewPage = false;
  return (type, text, attrs = {}) => {
    if ((type === "Action" || type === "Dialogue") && isFountainPageBreak(text)) {
      startNewPage = hasContent;
      return "";
    }
    const xml = paragraph(type, text, startNewPage ? { ...attrs, StartsNewPage: "Yes" } : attrs, encodeText);
    if (xml) {
      hasContent = true;
      startNewPage = false;
    }
    return xml;
  };
}

function screenplayParagraphTypeForLine(trimmed, previousType) {
  if (/^(INT|EXT|EST|INT\/EXT|I\/E)\./i.test(trimmed)) return "Scene Heading";
  if (/^(?:CUT TO:|DISSOLVE TO:|SMASH CUT TO:|MATCH CUT TO:|WIPE TO:|INTERCUT WITH:|FADE IN:|FADE IN ON:|FADE OUT:|FADE OUT\.|FADE TO BLACK:|FADE TO BLACK\.|SMASH TO BLACK:|THE END)$/i.test(trimmed)) {
    return "Transition";
  }
  if (/^\([^)\n]+\)$/.test(trimmed)) return "Parenthetical";
  if (
    trimmed === trimmed.toUpperCase() &&
    trimmed.length <= 32 &&
    /[A-Z]/.test(trimmed) &&
    !trimmed.includes(":") &&
    !trimmed.includes(".")
  ) {
    return "Character";
  }
  if (previousType === "Character" || previousType === "Parenthetical" || previousType === "Dialogue") {
    return "Dialogue";
  }
  return "Action";
}

function exportDraftToFDX(draft) {
  const render = createFDXBodyParagraph(escapeXml);
  const paragraphs = [];
  let previousType = null;
  for (const line of draft.split(/\r\n?|\n/)) {
    const trimmed = line.trim();
    if (!trimmed) {
      previousType = null;
      continue;
    }
    const type = screenplayParagraphTypeForLine(trimmed, previousType);
    const xml = render(type, line);
    if (xml) paragraphs.push('    ' + xml);
    previousType = xml ? type : null;
  }
  const body = paragraphs.join("\n");
  return XML_HEADER + '\n<FinalDraft DocumentType="Script" Template="No" Version="1">\n  <Content>\n' +
    body + '\n  </Content>\n</FinalDraft>\n';
}

function serializeHeading(heading, render = paragraph) {
  const t = trim(heading);
  if (!t) return "";
  return render("Scene Heading", t.toUpperCase());
}

function serializeAction(line, render = paragraph) {
  return render("Action", line?.text);
}

function serializeCharacter(line, render = paragraph) {
  const name = trim(line?.name);
  if (!name) return "";
  const supplied = Array.isArray(line?.dialogue) ? line.dialogue : [line?.dialogue];
  const dialogue = supplied.filter(value => trim(value));
  if (dialogue.length === 0) {
    return "";
  }
  const isDual = line?.dual === true || line?.isDual === true || String(line?.align || "").toLowerCase() === "dual";
  const out = [render("Character", name.toUpperCase(), isDual ? { DualDialogue: "Yes" } : {})];
  if (line?.parenthetical) {
    const p = trim(line.parenthetical).replace(/^\(|\)$/g, "");
    if (p) out.push(render("Parenthetical", `(${p})`, isDual ? { DualDialogue: "Yes" } : {}));
  }
  for (const d of dialogue) {
    out.push(render("Dialogue", d, isDual ? { DualDialogue: "Yes" } : {}));
  }
  return out.filter(Boolean).join("\n  ");
}

function serializeTransition(line, render = paragraph) {
  const t = trim(line?.text);
  if (!t) return "";
  const upper = t.toUpperCase();
  const formatted = line?.forced === true
    ? upper.replace(/^>\s*/, "")
    : (upper.endsWith("TO:") ? upper : `${upper.replace(/:$/, "")} TO:`);
  return render("Transition", formatted);
}

function serializeCentered(line, render = paragraph) {
  return render("General", line?.text, { Alignment: "Center" });
}

function serializeLyrics(line, render = paragraph) {
  return render("Lyrics", line?.text);
}

function serializeSection(line, render = paragraph) {
  // FDX has no native "Section" — render as a General paragraph the
  // reader can spot easily.
  const t = trim(line?.text);
  if (!t) return "";
  return render("General", `# ${t}`);
}

function serializeSynopsis(line, render = paragraph) {
  const t = trim(line?.text);
  if (!t) return "";
  return render("General", `= ${t}`);
}

function serializeLine(line, render = paragraph) {
  if (!line || typeof line !== "object") return "";
  switch (line.kind) {
    case "action":     return serializeAction(line, render);
    case "character":  return serializeCharacter(line, render);
    case "transition": return serializeTransition(line, render);
    case "centered":   return serializeCentered(line, render);
    case "lyrics":     return serializeLyrics(line, render);
    case "section":    return serializeSection(line, render);
    case "synopsis":   return serializeSynopsis(line, render);
    case "blank":      return "";
    default:           return "";
  }
}

function serializeScene(scene, index = 0, render = createFDXBodyParagraph()) {
  if (!scene || typeof scene !== "object") return "";
  const out = [];
  const heading = serializeHeading(scene.heading, render);
  if (heading) {
    // Scene numbers for Final Draft parity — A1, A2... per FDX Number attr on Scene Heading
    const number = index > 0 ? String(index) : "";
    const numbered = number ? heading.replace('<Paragraph Type="Scene Heading"', `<Paragraph Type="Scene Heading" Number="${escapeXml(number)}"`) : heading;
    out.push(numbered);
  }
  if (Array.isArray(scene.lines)) {
    for (const line of scene.lines) {
      const text = serializeLine(line, render);
      if (text) {
        const isRevision = line?.revision === true;
        const revised = isRevision ? text.replace('<Paragraph ', '<Paragraph Revision="1" ') : text;
        out.push(revised);
      }
    }
  }
  return out.filter(Boolean).join("\n  ");
}

const TITLE_FIELDS = Object.freeze([
  ["title", "Title"],
  ["credit", "Credit"],
  ["author", "Author"],
  ["source", "Source"],
  ["draftDate", "Draft Date"],
  ["contact", "Contact"],
  ["notes", "Notes"],
]);

function serializeTitlePage(title) {
  if (!title || typeof title !== "object" || Array.isArray(title)) return "";
  const paragraphs = [];
  // Auto-fill Draft Date for festival submission if title provided but date empty
  const filled = { ...title };
  if (trim(filled.title) && !trim(filled.draftDate)) {
    try { filled.draftDate = new Date().toISOString().slice(0, 10); } catch(_e) {}
  }
  for (const [key, label] of TITLE_FIELDS) {
    const value = trim(filled[key]);
    if (!value) continue;
    paragraphs.push(paragraph("General", `${label}: ${value}`, { Alignment: "Center" }));
  }
  if (paragraphs.length === 0) return "";
  return `<TitlePage>\n  <Content>\n    ${paragraphs.join("\n    ")}\n  </Content>\n</TitlePage>`;
}

function exportToFDX(screenplay = {}) {
  if (!screenplay || typeof screenplay !== "object") {
    return `${XML_HEADER}\n${FD_OPEN}\n  <Content/>\n${FD_CLOSE}\n`;
  }
  const scenes = Array.isArray(screenplay.scenes) ? screenplay.scenes : [];
  const render = createFDXBodyParagraph();
  const body = scenes
    .map((s, i) => serializeScene(s, i + 1, render))
    .filter(Boolean)
    .join("\n  ");
  const content = body
    ? `<Content>\n  ${body}\n</Content>`
    : `<Content/>`;
  const titlePage = serializeTitlePage(screenplay.title);
  const parts = [XML_HEADER, FD_OPEN, `  ${content}`];
  if (titlePage) parts.push(`  ${titlePage}`);
  parts.push(FD_CLOSE);
  return parts.join("\n") + "\n";
}

export {
  exportDraftToFDX,
  exportToFDX,
  serializeTitlePage,
  serializeHeading,
  serializeAction,
  serializeCharacter,
  serializeTransition,
  serializeCentered,
  serializeLyrics,
  serializeSection,
  serializeSynopsis,
  serializeScene,
  escapeXml,
};
