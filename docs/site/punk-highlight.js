hljs.registerLanguage("punk", (hljs) => {
  const keywords = {
    keyword: "app platform module exposing import as type alias fn if then else case of " +
      "fold in into with try return expect crash dbg not and or table migrate",
  };
  const atoms = [
    hljs.COMMENT("--", "$"),
    hljs.COMMENT(/\{-/, /-\}/, { contains: ["self"] }),
    { className: "string", begin: /'(?:\\(?:u\([\da-fA-F]+\)|.)|[^'\\\n])'/ },
    { className: "number", begin: /\b(?:0x[\da-fA-F_]+|0b[01_]+|\d[\d_]*(?:\.[\d_]+)?(?:[eE][+-]?\d+)?)\b/ },
    { className: "literal", begin: /\b(?:True|False)\b/ },
    { className: "type", begin: /\b[A-Z][A-Za-z0-9_]*\b/ },
  ];
  const interpolation = { className: "subst", begin: /\$\{/, end: /\}/, keywords };
  const strings = {
    className: "string",
    variants: [
      { begin: /"""/, end: /"""/ },
      { begin: /"/, end: /"|$/ },
    ],
    contains: [hljs.BACKSLASH_ESCAPE, interpolation],
  };
  const record = { begin: /\{/, end: /\}/, keywords };
  const expression = [...atoms, strings];
  record.contains = ["self", ...expression];
  interpolation.contains = [record, ...expression];

  return {
    name: "Punk",
    keywords,
    contains: expression,
  };
});
