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
#     quote      - word spans only: plain, esc, sq, dq, ansi, bt, subst or hd;
#                  hd is here-document text: body lines and the delimiter
#                  line, literal data that opens no quotes, comments or
#                  substitutions; "-" for every other kind
#     depth      - open groups at the span start (0 at top level)
# Spans partition the input exactly and in order, so joining their text
# reproduces it. The pass is pure structure: it never fails and never
# changes the text. It tracks shell quote families, escapes, comments,
# operators, here-documents, and command or parameter substitutions; text
# inside backticks is one opaque span.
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
function push_context(closer, mode, isarith) {
  nstack++
  stack_close[nstack] = closer
  stack_mode[nstack] = mode
  stack_arith[nstack] = isarith ? 1 : 0
  if (isarith) arith++
}
# Close the delimiter word at a token boundary. A word ends only where the
# shell's WORD token ends: a blank, newline or operator outside the
# substitutions the word itself opened. cancel also drops an operator left
# with no word before the newline or comment.
function hd_end_word(cancel) {
  if (!hd_wait) return
  if (hd_started && nstack <= hd_ctx) hd_queue()
  else if (cancel && nstack <= hd_ctx) hd_wait = 0
}
# Quote removal for a here-document delimiter word (see POSIX 2.7.4).
function hd_unquote(t,   n, i, c, nx, out, mode) {
  n = length(t); out = ""; mode = ""
  i = 1
  while (i <= n) {
    c = substr(t, i, 1)
    if (mode == "sq") {
      if (c == "'") { mode = ""; i++ }
      else { out = out c; i++ }
      continue
    }
    if (mode == "dq") {
      if (c == "\"") { mode = ""; i++ }
      else if (c == "\\") {
        nx = substr(t, i + 1, 1)
        if (nx == "\n") i += 2
        else if (nx == "\r" && substr(t, i + 2, 1) == "\n") i += 3
        else if (nx == "$" || nx == "`" || nx == "\"" || nx == "\\") { out = out nx; i += 2 }
        else { out = out c; i++ }
      } else { out = out c; i++ }
      continue
    }
    if (mode == "ansi") {
      if (c == "\\") { out = out substr(t, i, 2); i += 2 }
      else if (c == "'") { mode = ""; i++ }
      else { out = out c; i++ }
      continue
    }
    if (c == "'") { mode = "sq"; i++ }
    else if (c == "\"") { mode = "dq"; i++ }
    else if (c == "$" && substr(t, i + 1, 1) == "'") { mode = "ansi"; i += 2 }
    else if (c == "\\") {
      nx = substr(t, i + 1, 1)
      if (nx == "\n") i += 2
      else if (nx == "\r" && substr(t, i + 2, 1) == "\n") i += 3
      else if (nx == "") { out = out c; i++ }
      else { out = out nx; i += 2 }
    }
    else { out = out c; i++ }
  }
  return out
}
function hd_queue() {
  hd_n++
  hd_delim[hd_n] = hd_unquote(hd_raw)
  hd_strip[hd_n] = hd_strip_next
  hd_ctxq[hd_n] = hd_ctx
  hd_done[hd_n] = 0
  hd_left++
  hd_wait = 0; hd_started = 0; hd_raw = ""; hd_strip_next = 0
}
# Emit the pending here-document bodies this newline at depth may gather, in
# declaration order, from pos. A body runs to a line holding only its
# delimiter (leading tabs allowed and stripped for <<-); the delimiter line's
# newline is part of the body span. A document declared inside a substitution
# is read at that substitution's newline; one declared outside waits until a
# newline at its own depth or shallower.
function hd_body(s, pos, depth,   n, e, term, line, cmp, k, r) {
  n = length(s)
  while (hd_left && pos <= n) {
    k = 0
    for (r = 1; r <= hd_n; r++)
      if (!hd_done[r] && hd_ctxq[r] >= depth) { k = r; break }
    if (!k) break
    e = pos
    while (e <= n && substr(s, e, 1) != "\n" && substr(s, e, 1) != "\r") e++
    line = substr(s, pos, e - pos)
    term = e
    if (e <= n && substr(s, e, 1) == "\r" && substr(s, e + 1, 1) == "\n") term = e + 1
    cmp = line
    if (hd_strip[k]) sub(/^\t+/, "", cmp)
    emit(pos, term <= n ? term : n, "word", "hd", nstack)
    pos = term + 1
    if (cmp == hd_delim[k]) { hd_done[k] = 1; hd_left-- }
  }
  if (!hd_left) hd_n = 0
  return pos
}
function tokenize(s,   n, i, j, c, nx) {
  n = length(s)
  nspans = 0; nstack = 0; q = ""; wordstart = 1
  hd_n = 0; hd_left = 0; hd_wait = 0; hd_started = 0; hd_raw = ""
  hd_strip_next = 0; hd_last = 0; hd_ctx = 0; arith = 0
  i = 1
  while (i <= n) {
    if (hd_wait) {
      c = substr(s, i, 1)
      if (!hd_started) {
        if (c != " " && c != "\t") { hd_started = 1; hd_last = i }
      } else {
        hd_raw = hd_raw substr(s, hd_last, i - hd_last)
        hd_last = i
      }
    }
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
      hd_end_word(0)
      j = i
      while (j <= n && (substr(s, j, 1) == " " || substr(s, j, 1) == "\t")) j++
      emit(i, j - 1, "blank", "-", nstack); i = j; wordstart = 1
      continue
    }
    if (c == "\n" || c == "\r") {
      j = i
      if (c == "\r" && substr(s, i + 1, 1) == "\n") j = i + 1
      hd_end_word(1)
      emit(i, j, "newline", "-", nstack); i = j + 1
      if (hd_left) i = hd_body(s, i, nstack)
      wordstart = 1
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
      hd_end_word(1)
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
      if (nx == "(" || nx == "{") {
        emit(i, i + 1, "word", "subst", nstack)
        push_context(nx == "(" ? ")" : "}", "", nx == "(" && substr(s, i + 2, 1) == "(")
        i += 2; continue
      }
      emit(i, i, "word", "plain", nstack); i++; wordstart = 0
      continue
    }
    if (c == "(") {
      emit(i, i, "word", "subst", nstack)
      push_context(")", "", substr(s, i + 1, 1) == "(")
      i++; wordstart = 1; continue
    }
    if (c == ")" || c == "}") {
      if (nstack && stack_close[nstack] == c) {
        if (c == ")") hd_end_word(1)
        emit(i, i, "word", "subst", nstack)
        q = stack_mode[nstack]
        if (stack_arith[nstack]) arith--
        nstack--
        i++; wordstart = 0
        continue
      }
      if (c == ")") {
        hd_end_word(1)
        emit(i, i, "op", "-", nstack); i++; wordstart = 1; continue
      }
      emit(i, i, "word", "plain", nstack); i++; wordstart = 0
      continue
    }
    if (c == "<" && substr(s, i + 1, 1) == "<") {
      if (substr(s, i + 2, 1) == "<") {
        emit(i, i + 2, "op", "-", nstack)
        i += 3; wordstart = 1; continue
      }
      if (arith) {
        hd_end_word(0)
        emit(i, i + 1, "op", "-", nstack); i += 2; wordstart = 1; continue
      }
      hd_end_word(0)
      j = i + 1
      hd_strip_next = 0
      if (substr(s, j + 1, 1) == "-") { j++; hd_strip_next = 1 }
      emit(i, j, "op", "-", nstack)
      i = j + 1
      hd_wait = 1; hd_started = 0; hd_raw = ""; hd_ctx = nstack
      wordstart = 1
      continue
    }
    if (index(";&|<>", c)) {
      hd_end_word(0)
      emit(i, i, "op", "-", nstack); i++; wordstart = 1; continue
    }
    j = i
    while (j <= n) {
      c = substr(s, j, 1)
      if (c == " " || c == "\t" || c == "\n" || c == "\r") break
      if (index("\\'\"$`()}", c)) break
      if (index(";&|<>\n", c)) break
      j++
    }
    if (j > i) { emit(i, j - 1, "word", "plain", nstack); i = j; wordstart = 0; continue }
    emit(i, i, "word", "plain", nstack); i++; wordstart = 0
  }
  if (hd_wait && hd_started) {
    hd_raw = hd_raw substr(s, hd_last, n + 1 - hd_last)
    hd_queue()
  }
}
{ text = (rec++ ? text "\n" $0 : $0) }
END {
  tokenize(text)
  for (k = 1; k <= nspans; k++) print span_start[k], span_end[k], span_kind[k], span_quote[k], span_depth[k]
}
BEGIN { OFS = "\t" }
