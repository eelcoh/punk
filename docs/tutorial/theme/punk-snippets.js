(async () => {
  const snippets = document.querySelectorAll(".content pre > code.language-elm");
  if (!snippets.length) return;

  const { highlightPunk } = await import("../browser/syntax.mjs");
  for (const snippet of snippets) highlightPunk(snippet.textContent, snippet);
})();
