# Reads a shell command on stdin and prints each commit and push in it, in order:
# "<commit|push><TAB><new|-><TAB>dir". push covers git push and gh pr create. "new" means the command made the
# repo at dir itself, with git init or git clone. dir is "." for the current directory, and holds a "$" where
# its value can't be read.
#
# It splits words the way the shell does, because a regex over the text missed `bash -c "git commit"`,
# `git --no-pager commit`, `/usr/bin/git commit` and any commit after an apostrophe. A git subcommand it
# can't read (`git $x`) counts as a commit. Text in quotes, comments and heredocs is not a command unless
# a shell is told to run it.

BEGIN {
  SHELLS = "^(ba|z|da|k)?sh$"
  GIT_VALUE_OPTS = "^(-c|--git-dir|--work-tree|--namespace|--super-prefix|--config-env|--attr-source)$"
  TEXT_OPTS = "^(-[a-zA-Z]*[mFCctbB]|--(message|file|author|date|title|body|body-file|base|head))$"
  CREATE_VALUE_OPTS = "^(-[bocuj]|--(initial-branch|branch|origin|template|depth|config|separate-git-dir|reference|jobs|filter))$"
  TOPLEVEL = "$(git rev-parse --show-toplevel)"
  previous = "$OLDPWD"
}
{ src = src $0 "\n" }
END {
  len = length(src); pos = 1
  parse("")
}

function basename(s) { sub(/^.*\//, "", s); return s }

function join_dir(a, b) {
  sub(/^(\.\/+)+/, "", b)
  if (b != "/") sub(/\/+$/, "", b)
  if (b == "" || b == ".") return a
  if (b ~ /^[\/~$]/ || a == "") return b
  return a "/" b
}

function report(kind, d,   state) {
  state = in_new_repo(d) ? "new" : "-"
  if (d == "") d = "."
  if (d ~ /[\t\n]/) d = "$"
  print kind "\t" state "\t" d
}

function in_new_repo(d,   m) {
  if (d in made) return 1
  if (d !~ /\.\./) for (m in made) if (m != "" && index(d, m "/") == 1) return 1
  return 0
}

# git init [dir], git clone <url> [dir]: the directory the new repo lands in.
function new_repo(w, n, j, d,   verb, arg, args) {
  verb = w[j]
  for (j++; j <= n; j++) {
    if (w[j] ~ CREATE_VALUE_OPTS) j++
    else if (w[j] !~ /^-/) arg[++args] = w[j]
  }
  if (verb == "clone" && args == 1) { arg[2] = arg[1]; sub(/\/+$/, "", arg[2]); sub(/\.git$/, "", arg[2]); arg[2] = basename(arg[2]) }
  made[join_dir(d, arg[verb == "clone" ? 2 : 1])] = 1
}

function parse_text(text,   s, p, l, d, prev, dp) {
  s = src; p = pos; l = len; d = dir; prev = previous; dp = depth
  src = text "\n"; len = length(src); pos = 1
  parse("")
  src = s; pos = p; len = l; dir = d; previous = prev; depth = dp
}

# w holds the command being read: w[0] words in w[1..], the unfinished word in w["cur"].
function add(w, s) { w["cur"] = w["cur"] s; w["has"] = 1 }

function end_word(w,   s) {
  if (!w["has"]) return
  s = w["cur"]; w["cur"] = ""; w["has"] = 0
  if (w["redirect"]) { w["redirect"] = 0; return }
  w[++w[0]] = s
  if (basename(s) ~ SHELLS) w["shell"] = 1
}

function end_command(w,   n) {
  end_word(w); w["redirect"] = 0
  n = w[0]; w[0] = 0
  if (n) inspect(w, n)
}

# Reads commands up to `end`: ")" for a subshell or $(...), "`" for backticks, "" for the whole text.
function parse(end,   w, c, two, docs, ndocs, i, saved, prev, dp) {
  w[0] = 0; saved = dir; prev = previous; dp = depth
  while (pos <= len) {
    c = substr(src, pos, 1); two = substr(src, pos, 2)
    if (c == end && end != "") { pos++; break }
    if (two == "\\\n") pos += 2
    else if (c == "\\") { add(w, substr(src, pos + 1, 1)); pos += 2 }
    else if (c == "'") { pos++; add(w, single_quoted(0)) }
    else if (two == "$'") { pos += 2; add(w, single_quoted(1)) }
    else if (c == "\"") { pos++; double_quoted(w) }
    else if (c == "$" || c == "`") dollar(w, "")
    else if (c == "#" && !w["has"]) { while (pos <= len && substr(src, pos, 1) != "\n") pos++ }
    else if (c == " " || c == "\t") { end_word(w); pos++ }
    else if (c == "\n") {
      end_command(w); pos++
      for (i = 1; i <= ndocs; i++) heredoc(docs[i], w["shell"])
      ndocs = 0; w["shell"] = 0
    }
    else if (substr(src, pos, 3) == "<<<") { end_word(w); add(w, "<<<"); end_word(w); pos += 3 }
    else if (two == "<<" && match(substr(src, pos, 200), /^<<-?[ \t]*('[^'\n]+'|"[^"\n]+"|\\?[A-Za-z_][A-Za-z0-9_.-]*)/)) {
      end_word(w); docs[++ndocs] = substr(src, pos, RLENGTH); pos += RLENGTH
    }
    else if (c == "<" || c == ">" || two == "&>") {
      if (w["cur"] ~ /^[0-9]+$/) { w["cur"] = ""; w["has"] = 0 }
      end_word(w)
      while (pos <= len && substr(src, pos, 1) ~ /[<>&|]/) pos++
      w["redirect"] = 1
    }
    else if (c == "(") { end_command(w); pos++; parse(")") }
    else if (c ~ /[;&|)]/) { end_command(w); pos++ }
    else { add(w, c); pos++ }
  }
  end_command(w)
  if (end != "") { dir = saved; previous = prev; depth = dp }
}

function single_quoted(escapes,   c, s) {
  if (!escapes) {
    s = substr(src, pos); c = index(s, "'"); if (!c) c = length(s) + 1
    pos += c
    return substr(s, 1, c - 1)
  }
  while (pos <= len && (c = substr(src, pos, 1)) != "'") {
    if (c == "\\") { pos++; c = substr(src, pos, 1) }
    s = s c; pos++
  }
  pos++
  return s
}

function double_quoted(w,   c, d) {
  add(w, "")
  while (pos <= len && (c = substr(src, pos, 1)) != "\"") {
    if (c == "\\") {
      d = substr(src, pos + 1, 1); pos += 2
      if (d != "\n") add(w, (d ~ /["\\$`]/ ? "" : "\\") d)
    }
    else if (c == "$" || c == "`") dollar(w, "\"")
    else { add(w, c); pos++ }
  }
  pos++
}

# A substitution runs its own commands. The word it is in keeps a "$" to say its value is unknown, numbered so
# that two substitutions never look like the same directory. quote is the quote the "$" is in, if any.
function dollar(w, quote,   close_at, after) {
  # The current repo's top level, as a whole word, is still this repo. With more text it can be another one.
  if (w["cur"] == "" && substr(src, pos, length(TOPLEVEL)) == TOPLEVEL) {
    after = substr(src, pos + length(TOPLEVEL), 2)
    if (quote == "" ? after ~ /^[ \t\n;&|)]/ : after ~ /^"[ \t\n;&|)]/) { pos += length(TOPLEVEL); add(w, "."); return }
  }
  if (substr(src, pos, 1) == "`") { pos++; parse("`"); add(w, "$(" ++substitutions ")") }
  else if (substr(src, pos, 3) == "$((" && (close_at = index(substr(src, pos), "))"))) { pos += close_at + 1; add(w, "$") }
  else if (substr(src, pos, 2) == "$(") { pos += 2; parse(")"); add(w, "$(" ++substitutions ")") }
  else { pos++; add(w, "$") }
}

# Skips a heredoc body, or reads it as commands when a shell on that line runs it. With no closing line
# it wasn't a heredoc, so nothing is skipped.
function heredoc(op, runs,   start, body, line, nl, dash) {
  start = pos; dash = (op ~ /^<<-/)
  gsub(/^<<-?[ \t]*["'\\]?|["']$/, "", op)
  while (pos <= len) {
    nl = index(substr(src, pos), "\n")
    line = nl ? substr(src, pos, nl - 1) : substr(src, pos)
    pos = nl ? pos + nl : len + 1
    if (dash) sub(/^\t+/, "", line)
    if (line == op) { if (runs) parse_text(body); return }
    body = body line "\n"
  }
  pos = start
}

function inspect(w, n,   k, i, j, b, text, old) {
  for (k = 1; k <= n && w[k] ~ /^([A-Za-z_][A-Za-z0-9_]*=.*|if|then|else|elif|do|while|until|!|[{]|time|builtin|command)$/;) k++
  if (k > n) return
  if (w[k] == "cd" || w[k] == "pushd") {
    for (j = k + 1; j <= n && w[j] ~ /^-(-|[LPe]+)$/;) j++
    old = dir
    if (w[k] == "pushd") stack[++depth] = dir
    if (j > n) dir = "~"
    else dir = w[j] == "-" ? previous : join_dir(dir, w[j])
    previous = old
    return
  }
  if (w[k] == "popd") {
    if (depth > 0) { previous = dir; dir = stack[depth--] }
    return
  }
  if (w[k] == "eval") {
    for (j = k + 1; j <= n; j++) text = text " " w[j]
    parse_text(text)
    return
  }
  # Any word, not just the first: `env X=1 git commit`, `xargs git commit`, `timeout 60 bash -c ...`.
  for (i = k; i <= n; i++) {
    b = basename(w[i])
    if (b == "git") git_command(w, n, i, 1)
    else if (b == "gh") gh_command(w, n, i)
    else if (b ~ SHELLS) shell_command(w, n, i)
    else if (i == k && b ~ /^[$]/) git_command(w, n, i, 0)
  }
}

function shell_command(w, n, i,   j) {
  for (j = i + 1; j <= n; j++) {
    if (w[j] == "<<<") { parse_text(w[j + 1]); return }
    if (w[j] ~ /^-[a-zA-Z]*c[a-zA-Z]*$/) {
      for (j++; j <= n && w[j] ~ /^[-+]/;) j += (w[j] ~ /^[-+][a-zA-Z]*[oO]$/ ? 2 : 1)
      if (j <= n) parse_text(w[j])
      return
    }
  }
}

function dry_run(w, n, j) {
  for (; j <= n && w[j] != "--"; j++) if (w[j] == "--dry-run" && w[j - 1] !~ TEXT_OPTS) return 1
  return 0
}

# sure: the program is git by name. For `$GIT commit` only a readable commit or push counts.
function git_command(w, n, i, sure,   j, d, kind) {
  d = dir
  for (j = i + 1; j <= n && w[j] ~ /^-/;) {
    if (w[j] == "-C") d = join_dir(d, w[j + 1])
    j += (w[j] == "-C" || w[j] ~ GIT_VALUE_OPTS) ? 2 : 1
  }
  if (j > n) return
  if (w[j] == "init" || w[j] == "clone") new_repo(w, n, j, d)
  if (w[j] == "commit" || w[j] == "push") kind = w[j]
  else if (sure && w[j] ~ /[$]/) kind = "commit"
  if (kind != "" && !dry_run(w, n, j + 1)) report(kind, d)
}

function gh_command(w, n, i,   j, verb) {
  for (j = i + 1; j <= n && verb !~ / .* /; j++) {
    if (w[j] == "-R" || w[j] == "--repo") j++
    else if (w[j] !~ /^-/) verb = verb " " w[j]
  }
  if (verb ~ /^ pr (create|new)$/ && !dry_run(w, n, i + 1)) report("push", dir)
}
