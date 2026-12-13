// The least grammar with a chain in it, for the tests: 1+2+3 is ((1+2)+3), so each sum has the one
// before inside it and they all begin at the same byte. JSON has nothing like that.
//
// parser.wasm is it, by the tree-sitter CLI 0.26.9: `tree-sitter generate`, with a tree-sitter.json
// that names it, then `tree-sitter build --wasm`.
export default grammar({
  name: "sums",

  rules: {
    numbers: ($) => repeat($._number),
    _number: ($) => choice($.sum, $.group, $.number),
    sum: ($) => prec.left(seq($._number, "+", $._number)),
    group: ($) => seq("(", $._number, ")"),
    number: (_) => /\d+/,
  },
});
