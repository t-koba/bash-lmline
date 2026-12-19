# lmline clipboard tokenizer.
# Interface: reads text as records on stdin (records joined with newline)
# and writes one span per line, tab-separated:
#   start end kind quote depth
#     start, end - 1-based inclusive byte positions in the joined input.
#                  The unit is bytes, so run the tokenizer with LC_ALL=C:
#                  mawk is byte-oriented in every locale, but gawk and
#                  One True Awk count characters in a multibyte locale
#                  (and bash substring indices are characters in UTF-8).
#     kind       - word, blank, newline, op or comment
#     quote      - word spans only: plain, esc, sq, dq, ansi, bt or subst;
#                  "-" for every other kind
#     depth      - open groups at the span start (0 at top level)
# Spans partition the input exactly and in order, so joining their text
# reproduces it. The pass is pure structure: it never fails and never
# changes the text. It tracks shell quote families, escapes, comments,
# operators, and command or parameter substitutions; text inside backticks
# is one opaque span.
function emit(at, to, kind, quote, depth) {
  if (at > to) return
  if (nspans && at == span_end[nspans] + 1 && kind == span_kind[nspans] && quote == span_quote[nspans] && depth == span_depth[nspans]) {
    span_end[nspans] = to
    return
  }
  nspans++
  span_start[nspans] = at
  span_end[nspans] = to
  span_kind[nspans] = kind
  span_quote[nspans] = quote
  span_depth[nspans] = depth
}
function push_context(closer, mode) {
  nstack++
  stack_close[nstack] = closer
  stack_mode[nstack] = mode
}
function tokenize(s,   n, i, j, c, nx) {
  n = length(s)
  nspans = 0; nstack = 0; q = ""; wordstart = 1
  i = 1
  while (i <= n) {
    c = substr(s, i, 1)
    if (q == "sq") {
      j = i
      while (j <= n && substr(s, j, 1) != "'") j++
      if (j > n) { emit(i, n, "word", "sq", nstack); i = n + 1 }
      else { emit(i, j, "word", "sq", nstack); i = j + 1 }
      q = ""; wordstart = 0
      continue
    }
    if (q == "ansi") {
      j = i
      while (j <= n) {
        c = substr(s, j, 1)
        if (c == "\\") { j += 2; continue }
        if (c == "'") { j++; break }
        j++
      }
      if (j > n + 1) j = n + 1
      emit(i, j - 1, "word", "ansi", nstack)
      i = j; q = ""; wordstart = 0
      continue
    }
    if (q == "bt") {
      j = i
      while (j <= n) {
        c = substr(s, j, 1)
        if (c == "\\") { j += 2; continue }
        if (c == "`") { j++; break }
        j++
      }
      if (j > n + 1) j = n + 1
      emit(i, j - 1, "word", "bt", nstack)
      q = stack_mode[nstack]; nstack--
      i = j; wordstart = 0
      continue
    }
    if (q == "dq") {
      j = i
      while (j <= n) {
        c = substr(s, j, 1)
        if (c == "\\") { j += 2; continue }
        if (c == "\"") break
        if (c == "`") break
        if (c == "$" && (substr(s, j + 1, 1) == "(" || substr(s, j + 1, 1) == "{")) break
        j++
      }
      if (j > n) { emit(i, n, "word", "dq", nstack); i = n + 1; q = ""; wordstart = 0; continue }
      c = substr(s, j, 1)
      if (c == "\"") { emit(i, j, "word", "dq", nstack); i = j + 1; q = ""; wordstart = 0; continue }
      if (j > i) emit(i, j - 1, "word", "dq", nstack)
      if (c == "`") { emit(j, j, "word", "bt", nstack); push_context("`", "dq"); i = j + 1; q = "bt"; continue }
      nx = substr(s, j + 1, 1)
      emit(j, j + 1, "word", "subst", nstack)
      push_context(nx == "(" ? ")" : "}", "dq")
      i = j + 2; q = ""
      continue
    }
    # Unquoted context.
    if (c == " " || c == "\t") {
      j = i
      while (j <= n && (substr(s, j, 1) == " " || substr(s, j, 1) == "\t")) j++
      emit(i, j - 1, "blank", "-", nstack); i = j; wordstart = 1
      continue
    }
    if (c == "\n" || c == "\r") {
      j = i
      if (c == "\r" && substr(s, i + 1, 1) == "\n") j = i + 1
      emit(i, j, "newline", "-", nstack); i = j + 1; wordstart = 1
      continue
    }
    if (c == "\\") {
      j = i + 1
      nx = substr(s, i + 1, 1)
      if (nx == "\r" && substr(s, i + 2, 1) == "\n") j = i + 2
      if (j > n) j = n
      emit(i, j, "word", "esc", nstack); i = j + 1
      if (!(nx == "\n" || nx == "\r")) wordstart = 0
      continue
    }
    if (c == "#" && wordstart && !(nstack && stack_close[nstack] == "}")) {
      j = i
      while (j <= n && substr(s, j, 1) != "\n") j++
      emit(i, j - 1, "comment", "-", nstack); i = j
      continue
    }
    if (c == "'") { emit(i, i, "word", "sq", nstack); i++; q = "sq"; continue }
    if (c == "\"") { emit(i, i, "word", "dq", nstack); i++; q = "dq"; continue }
    if (c == "`") { emit(i, i, "word", "bt", nstack); push_context("`", ""); i++; q = "bt"; continue }
    if (c == "$") {
      nx = substr(s, i + 1, 1)
      if (nx == "'") { emit(i, i + 1, "word", "ansi", nstack); i += 2; q = "ansi"; continue }
      if (nx == "(" || nx == "{") { emit(i, i + 1, "word", "subst", nstack); push_context(nx == "(" ? ")" : "}", ""); i += 2; continue }
      emit(i, i, "word", "plain", nstack); i++; wordstart = 0
      continue
    }
    if (c == "(") { emit(i, i, "word", "subst", nstack); push_context(")", ""); i++; wordstart = 1; continue }
    if (c == ")" || c == "}") {
      if (nstack && stack_close[nstack] == c) {
        emit(i, i, "word", "subst", nstack)
        q = stack_mode[nstack]; nstack--
        i++; wordstart = 0
        continue
      }
      if (c == ")") { emit(i, i, "op", "-", nstack); i++; wordstart = 1; continue }
      emit(i, i, "word", "plain", nstack); i++; wordstart = 0
      continue
    }
    if (index(";&|<>", c)) { emit(i, i, "op", "-", nstack); i++; wordstart = 1; continue }
    j = i
    while (j <= n) {
      c = substr(s, j, 1)
      if (c == " " || c == "\t" || c == "\n" || c == "\r") break
      if (index("\\'\"$`()}", c)) break
      if (index(";&|<>", c)) break
      j++
    }
    if (j > i) { emit(i, j - 1, "word", "plain", nstack); i = j; wordstart = 0; continue }
    emit(i, i, "word", "plain", nstack); i++; wordstart = 0
  }
}
{ text = (rec++ ? text "\n" $0 : $0) }
END {
  tokenize(text)
  for (k = 1; k <= nspans; k++) print span_start[k], span_end[k], span_kind[k], span_quote[k], span_depth[k]
}
BEGIN { OFS = "\t" }
