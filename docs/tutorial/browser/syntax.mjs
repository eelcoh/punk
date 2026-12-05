const tokens = /(?<comment>--[^\n]*|\{-[\s\S]*?(?:-\}|$))|(?<string>"(?:\\[\s\S]|[^"\\])*"?|'(?:\\.|[^'\\])')|(?<number>\b(?:0x[0-9a-fA-F_]+|0b[01_]+|0o[0-7_]+|[0-9][0-9_]*(?:\.[0-9_]+)?(?:[eE][+-]?[0-9_]+)?)\b)|(?<name>[A-Za-z_][A-Za-z_0-9]*!?)|(?<operator>[:=+*/<>|&^!?%-]+)/g;
const keywords = new Set("module exposing import as type alias fn if then else case of try expect app platform table migrate fold into".split(" "));

export function highlightPunk(source, layer) {
  const fragment = document.createDocumentFragment();
  let end = 0;
  for (const match of source.matchAll(tokens)) {
    fragment.append(source.slice(end, match.index));
    let kind = Object.keys(match.groups).find(key => match.groups[key] != null);
    if (kind === "name") {
      kind = keywords.has(match[0].replace(/!$/, "")) ? "keyword" : /^[A-Z]/.test(match[0]) ? "type" : "";
    }
    if (kind) {
      const token = document.createElement("span");
      token.className = `punk-token-${kind}`;
      token.textContent = match[0];
      fragment.append(token);
    } else {
      fragment.append(match[0]);
    }
    end = match.index + match[0].length;
  }
  fragment.append(source.slice(end));
  layer.replaceChildren(fragment);
}
