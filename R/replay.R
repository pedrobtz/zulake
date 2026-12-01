# Log replay (design section 4.2; the protocol's "Action Reconciliation").
#
# Replay starts from the latest whole checkpoint at or before the version
# (checkpoint.R), or from commit 0 when there is none or none can be read,
# and applies the commits after it, with log compaction files in place of
# the commits they cover.

# The files to read, in order, to go from `start` to `version`: one row per
# file, `name`, `from` and `to` (the versions it covers). Greedy: at each
# version, the compaction file that starts there and reaches furthest
# without passing `version`, else the commit itself. `failed` holds the
# checkpoints that could not be read (conditions), for the error when a
# commit is missing. `fallback` holds, for a compaction file whose commits
# are all in the log, their names: replay() reads them instead when the
# compaction file cannot be read (#69).
replay_plan <- function(entries, version, start = 0, failed = list()) {
  commits <- entries[entries$kind == "commit", , drop = FALSE]
  compactions <- entries[
    entries$kind == "compaction" & entries$end_version <= version,
    ,
    drop = FALSE
  ]
  files <- character()
  from <- numeric()
  to <- numeric()
  fallback <- list()
  at <- start
  while (at <= version) {
    hit <- which(compactions$version == at)
    if (length(hit)) {
      best <- hit[which.max(compactions$end_version[hit])]
      end <- compactions$end_version[best]
      covered <- match(seq(at, end), commits$version)
      files <- c(files, compactions$name[best])
      from <- c(from, at)
      to <- c(to, end)
      fallback[[length(files)]] <- if (!anyNA(covered)) commits$name[covered]
      at <- end + 1
      next
    }
    hit <- match(at, commits$version)
    if (is.na(hit)) {
      missing_commit(entries, at, start, version, failed)
    }
    files <- c(files, commits$name[hit])
    from <- c(from, at)
    to <- c(to, at)
    fallback[length(files)] <- list(NULL)
    at <- at + 1
  }
  length(fallback) <- length(files)
  new_data_frame(list(name = files, from = from, to = to, fallback = fallback))
}

# A commit replay needs is not in the log. From commit 0, with a checkpoint
# at or before `version` that is not whole or cannot be read: the log has
# neither, `zulake_error_checkpoint_unreadable`. Otherwise, with a
# checkpoint after `version`: the commits before that checkpoint were cleaned
# up, as the protocol allows, so the version is gone, `zulake_error_version`;
# unless an older commit is still there: cleanup removes the oldest commits
# first, so that is a hole in the log, which is corrupt (#70). With neither,
# the log is corrupt.
missing_commit <- function(entries, at, start, version, failed) {
  if (start == 0 && length(failed)) {
    e <- failed[[which.max(vapply(failed, function(f) f$checkpoint, 0))]]
    zulake_abort(
      "checkpoint_unreadable",
      sprintf(
        paste(
          "Version %s needs the checkpoint at version %s, since commit %s is no",
          "longer in the log, and %s"
        ),
        format_number(version),
        format_number(e$checkpoint),
        format_number(at),
        conditionMessage(e)
      ),
      version = version,
      checkpoint = e$checkpoint,
      parent = e
    )
  }
  later <- entries$version[
    entries$kind == "checkpoint" & entries$version > version
  ]
  older <- any(entries$kind == "commit" & entries$version < at)
  if (length(later) && !older) {
    zulake_abort(
      "version",
      sprintf(
        paste(
          "Version %s can no longer be built: commit %s is gone from the log,",
          "which a checkpoint at version %s replaces."
        ),
        format_number(version),
        format_number(at),
        format_number(min(later))
      ),
      version = version
    )
  }
  zulake_abort(
    "corrupt_log",
    sprintf(
      "commit %s (%s) is missing from the log, and no checkpoint covers it.",
      format_number(at),
      commit_name(at)
    ),
    version = at
  )
}

# The table's state at `version`: from the latest whole checkpoint at or
# before it that can be read (`sets`, from checkpoint_sets()), else from
# commit 0. A checkpoint that cannot be read, or whose actions break the
# protocol (#129), is passed over: the commits hold the same state. `read` returns a JSON log file's actions by name,
# `read_cp` a checkpoint's.
replay_state <- function(entries, sets, version, read, read_cp) {
  failed <- list()
  for (v in incomplete_checkpoints(entries, sets)) {
    if (v <= version) {
      failed[[length(failed) + 1L]] <- zulake_condition(
        "checkpoint_unreadable",
        sprintf(
          "the checkpoint at version %s is missing a part.",
          format_number(v)
        ),
        checkpoint = v
      )
    }
  }
  for (set in sets) {
    cp <- set$version[1L]
    if (cp > version) {
      next
    }
    checked <- tryCatch(
      read_cp(set),
      zulake_error_checkpoint_unreadable = function(e) e
    )
    if (inherits(checked, "condition")) {
      failed[[length(failed) + 1L]] <- checked
      next
    }
    plan <- replay_plan(entries, version, start = cp + 1)
    return(replay(plan, read, checked))
  }
  replay(replay_plan(entries, version, 0, failed), read)
}

# The table's state after applying a checkpoint's checked actions
# (check_checkpoint()), if any, then `plan`'s files in order: protocol,
# metadata, live files, tombstones, transactions and domains. `read`
# returns a file's actions by name.
replay <- function(plan, read, checkpoint = NULL) {
  state <- new.env(parent = emptyenv())
  state$protocol <- NULL
  state$metadata <- NULL
  state$adds <- new.env(parent = emptyenv())
  state$removes <- new.env(parent = emptyenv())
  state$odd_keys <- character()
  state$txns <- list()
  state$domains <- list()
  if (!is.null(checkpoint)) {
    apply_checked(state, checkpoint)
  }
  for (i in seq_len(nrow(plan))) {
    name <- plan$name[i]
    commits <- plan$fallback[[i]]
    kind <- if (is_compaction_name(name)) "compaction" else "commit"
    if (is.null(commits)) {
      apply_checked(state, check_file(name, read(name), kind))
      next
    }
    # A compaction file that cannot be read, or whose actions its checks
    # refuse, is passed over for the commits it covers, which hold the same
    # actions (#69, #117).
    checked <- tryCatch(
      check_file(name, read(name), kind),
      zulake_error = function(e) {
        if (inherits(e, "zulake_error_auth")) stop(e) else NULL
      }
    )
    if (is.null(checked)) {
      for (commit in commits) {
        apply_file(state, commit, read(commit))
      }
    } else {
      apply_checked(state, checked)
    }
  }
  if (is.null(state$protocol)) {
    zulake_abort("corrupt_log", "the log has no `protocol` action.")
  }
  if (is.null(state$metadata)) {
    zulake_abort("corrupt_log", "the log has no `metaData` action.")
  }
  state
}

# Whether a log file name is a log compaction file's.
is_compaction_name <- function(name) {
  grepl("[.]compacted[.]json$", name)
}

# One commit, compaction or checkpoint file (`kind`), checked, then applied
# to the replay state `st`.
apply_file <- function(st, name, actions, kind = "commit") {
  apply_checked(st, check_file(name, actions, kind))
}

# The actions of one log file, checked, as list(name, adds, removes,
# protocol, metadata, txns, domains): what apply_checked() applies. Nothing
# is applied here, so a compaction file these checks refuse can still be
# passed over for its commits (#117).
#
# Actions inside one file have no order, and the protocol forbids an add
# and a remove of one logical file (`(path, deletionVector.uniqueId)`) in
# one version: in a commit or a compaction file that is a corrupt log
# (#103). The same path with another deletion vector is another logical
# file, the legal update of its vector. In a commit, two adds, or two
# removes, of one path are a corrupt log too, whatever their deletion
# vectors (#106); a compaction file holds a reconciled range of versions,
# in which a path can change its deletion vector more than once, so there
# only two actions of one type for one logical file are (#117). A
# checkpoint (`kind = "checkpoint"`) is the reconciled state, and is not
# checked here.
check_file <- function(name, actions, kind = "commit") {
  out <- list(
    name = name,
    adds = list(),
    removes = list(),
    protocol = NULL,
    metadata = NULL,
    txns = list(),
    domains = list()
  )
  for (a in actions) {
    if (!is.null(a[["add"]])) {
      out$adds[[length(out$adds) + 1L]] <- check_add(a[["add"]], name)
    }
    if (!is.null(a[["remove"]])) {
      out$removes[[length(out$removes) + 1L]] <- check_remove(
        a[["remove"]],
        name
      )
    }
    if (!is.null(a[["protocol"]])) {
      if (!is.null(out$protocol)) {
        zulake_abort(
          "corrupt_log",
          sprintf(
            "log file %s has two `protocol` actions.",
            format_string(name)
          ),
          file = name
        )
      }
      out$protocol <- check_protocol(a[["protocol"]], name)
    }
    if (!is.null(a[["metaData"]])) {
      if (!is.null(out$metadata)) {
        zulake_abort(
          "corrupt_log",
          sprintf(
            "log file %s has two `metaData` actions.",
            format_string(name)
          ),
          file = name
        )
      }
      out$metadata <- check_metadata(a[["metaData"]], name)
    }
    if (!is.null(a[["txn"]])) {
      out$txns[[length(out$txns) + 1L]] <- check_txn(a[["txn"]], name)
    }
    if (!is.null(a[["domainMetadata"]])) {
      out$domains[[length(out$domains) + 1L]] <- check_domain(
        a[["domainMetadata"]],
        name
      )
    }
  }
  if (kind == "checkpoint") {
    return(out)
  }
  key <- if (kind == "commit") {
    function(x) x[["path"]]
  } else {
    file_key
  }
  check_once(out$adds, name, "adds", key, kind)
  check_once(out$removes, name, "removes", key, kind)
  if (length(out$adds) && length(out$removes)) {
    added <- vapply(out$adds, file_key, "")
    both <- match(vapply(out$removes, file_key, ""), added)
    both <- both[!is.na(both)]
    if (length(both)) {
      path <- out$adds[[both[1L]]][["path"]]
      zulake_abort(
        "corrupt_log",
        sprintf(
          "log file %s both adds and removes %s, which the protocol forbids in one version.",
          format_string(name),
          format_string(path)
        ),
        file = name,
        path = path
      )
    }
  }
  out
}

# A checkpoint's actions, checked as check_file() checks them, with the
# `protocol` and `metaData` every checkpoint holds. A checkpoint these checks
# refuse is passed over for an earlier one or the commits, as one that cannot
# be read is (#129; read_checkpoint()).
check_checkpoint <- function(name, actions) {
  checked <- check_file(name, actions, "checkpoint")
  for (what in c("protocol", "metadata")) {
    if (is.null(checked[[what]])) {
      zulake_abort(
        "corrupt_log",
        sprintf(
          "checkpoint %s has no `%s` action.",
          format_string(name),
          if (what == "metadata") "metaData" else what
        ),
        file = name
      )
    }
  }
  checked
}

# Applies a check_file() result to the replay state `st`: removes before
# adds, then the protocol, metadata, transactions and domains.
apply_checked <- function(st, checked) {
  for (r in checked$removes) {
    key <- file_symbol(st, file_key(r))
    if (exists(key, envir = st$adds, inherits = FALSE)) {
      rm(list = key, envir = st$adds)
    }
    assign(key, r, envir = st$removes)
  }
  for (a in checked$adds) {
    key <- file_symbol(st, file_key(a))
    if (exists(key, envir = st$removes, inherits = FALSE)) {
      rm(list = key, envir = st$removes)
    }
    assign(key, a, envir = st$adds)
  }
  if (!is.null(checked$protocol)) {
    st$protocol <- checked$protocol
  }
  if (!is.null(checked$metadata)) {
    st$metadata <- checked$metadata
  }
  for (txn in checked$txns) {
    st$txns[[txn[["appId"]]]] <- txn
  }
  for (dm in checked$domains) {
    if (isTRUE(dm[["removed"]])) {
      st$domains[[dm[["domain"]]]] <- NULL
    } else {
      st$domains[[dm[["domain"]]]] <- dm
    }
  }
  invisible(st)
}

# At most one action of a type (add or remove) per `key` in one log file:
# in a commit the key is the path, whatever its deletion vector (#106): two
# adds of one path under two deletion vectors would otherwise both be live,
# and the file read twice. In a compaction file it is the logical file
# (#117). Refused whether or not the two actions differ.
check_once <- function(actions, name, what, key, kind) {
  if (length(actions) < 2L) {
    return(invisible())
  }
  keys <- vapply(actions, key, "")
  d <- anyDuplicated(keys)
  if (d) {
    path <- actions[[d]][["path"]]
    zulake_abort(
      "corrupt_log",
      sprintf(
        "log file %s %s %s twice, which the protocol forbids in one %s.",
        format_string(name),
        what,
        format_string(path),
        if (kind == "commit") "commit" else "compaction file"
      ),
      file = name,
      path = path
    )
  }
  invisible()
}

# The protocol's key for a logical file: `(path, deletionVector.uniqueId)`.
file_key <- function(action) {
  paste0(action[["path"]], "\x1f", dv_unique_id(action[["deletionVector"]]))
}

# The name a file key is kept under in the replay environments. A key of
# ASCII bytes short of R's 10000-byte limit on names is its own name; any
# other (a long inline deletion vector, a non-ASCII path, which R would
# translate to the session's encoding and could merge with another under
# LC_ALL=C) is found by match() among the replay's `odd_keys`, and named
# by its position there (#50).
file_symbol <- function(st, key) {
  if (
    nchar(key, type = "bytes") < 9000L && all(charToRaw(key) < as.raw(0x80))
  ) {
    return(paste0("a", key))
  }
  i <- match(key, st$odd_keys)
  if (is.na(i)) {
    st$odd_keys <- c(st$odd_keys, key)
    i <- length(st$odd_keys)
  }
  paste0("o", i)
}

# `deletionVector.uniqueId`: storage type and path or inline vector, then
# `@offset` when there is an offset; "" for no deletion vector.
dv_unique_id <- function(dv) {
  if (is.null(dv)) {
    return("")
  }
  id <- paste0(dv[["storageType"]], dv[["pathOrInlineDv"]])
  if (!is.null(dv[["offset"]])) {
    id <- paste0(id, "@", int_text(dv[["offset"]]))
  }
  id
}

# ---- action checks -------------------------------------------------------
#
# The fields the protocol marks required, and the types replay relies on.
# Unknown fields and unknown actions are ignored, as the protocol requires.

bad_action <- function(name, action, problem, ...) {
  zulake_abort(
    "corrupt_log",
    sprintf(
      "log file %s has a `%s` action %s.",
      format_string(name),
      action,
      problem
    ),
    file = name,
    action = action,
    ...
  )
}

check_add <- function(x, name) {
  if (!is.list(x) || !is_string(x[["path"]]) || !nzchar(x[["path"]])) {
    bad_action(name, "add", "without a `path`")
  }
  if (!is_whole_or_marked(x[["size"]]) || is_negative(x[["size"]])) {
    bad_action(
      name,
      "add",
      sprintf("for %s without a valid `size`", format_string(x[["path"]])),
      value = written_value(x[["size"]])
    )
  }
  if (
    !is.null(x[["partitionValues"]]) && !is_value_map(x[["partitionValues"]])
  ) {
    bad_action(
      name,
      "add",
      sprintf(
        "for %s whose `partitionValues` is not a map of strings",
        format_string(x[["path"]])
      )
    )
  }
  check_dv(x[["deletionVector"]], name, "add", x[["path"]])
  x
}

check_remove <- function(x, name) {
  if (!is.list(x) || !is_string(x[["path"]]) || !nzchar(x[["path"]])) {
    bad_action(name, "remove", "without a `path`")
  }
  check_dv(x[["deletionVector"]], name, "remove", x[["path"]])
  x
}

check_dv <- function(dv, name, action, path) {
  if (is.null(dv)) {
    return(invisible())
  }
  ok <- is.list(dv) &&
    is_string(dv[["storageType"]]) &&
    dv[["storageType"]] %in% c("u", "i", "p") &&
    is_string(dv[["pathOrInlineDv"]]) &&
    (is.null(dv[["offset"]]) || is_whole_or_marked(dv[["offset"]]))
  if (!ok) {
    bad_action(
      name,
      action,
      sprintf("for %s with a malformed `deletionVector`", format_string(path))
    )
  }
  invisible()
}

# A JSON object whose values are strings or null.
is_value_map <- function(x) {
  is.list(x) &&
    (!length(x) || !is.null(names(x))) &&
    all(vapply(x, function(v) is.null(v) || is_string(v), logical(1L)))
}

check_protocol <- function(x, name) {
  if (
    !is.list(x) ||
      !is_whole(x[["minReaderVersion"]]) ||
      !is_whole(x[["minWriterVersion"]])
  ) {
    bad_action(
      name,
      "protocol",
      "without whole-number `minReaderVersion` and `minWriterVersion`"
    )
  }
  for (field in c("readerFeatures", "writerFeatures")) {
    f <- x[[field]]
    if (
      !is.null(f) &&
        !(is.character(f) && !anyNA(f)) &&
        !(is.logical(f) && !length(f))
    ) {
      bad_action(
        name,
        "protocol",
        sprintf("whose `%s` is not an array of strings", field)
      )
    }
  }
  # Reader features are listed exactly when the reader version is 3, as
  # PROTOCOL.md's table features say and deltalake 1.7.0 checks (#129). An
  # empty list is a list. Versions past 3 are refused by the gate.
  reader <- x[["minReaderVersion"]]
  listed <- !is.null(x[["readerFeatures"]])
  if (reader < 3 && listed) {
    bad_action(
      name,
      "protocol",
      sprintf(
        "with `readerFeatures` and reader version %s; only version 3 lists them",
        format_number(reader)
      )
    )
  }
  if (reader == 3 && !listed) {
    bad_action(
      name,
      "protocol",
      "with reader version 3 and no `readerFeatures`, which version 3 must list"
    )
  }
  x
}

check_metadata <- function(x, name) {
  if (!is.list(x) || !is_string(x[["id"]]) || !is_string(x[["schemaString"]])) {
    bad_action(name, "metaData", "without an `id` and a `schemaString`")
  }
  pc <- x[["partitionColumns"]]
  if (!(is.character(pc) && !anyNA(pc)) && !(is.logical(pc) && !length(pc))) {
    bad_action(
      name,
      "metaData",
      "whose `partitionColumns` is not an array of strings"
    )
  }
  x[["partitionColumns"]] <- as.character(pc)
  if (!is.null(x[["configuration"]]) && !is_value_map(x[["configuration"]])) {
    bad_action(
      name,
      "metaData",
      "whose `configuration` is not a map of strings"
    )
  }
  x[["schema"]] <- tryCatch(
    zujson::json_parse(x[["schemaString"]]),
    zujson_error = function(e) {
      bad_action(name, "metaData", "whose `schemaString` is not valid JSON")
    }
  )
  # The schema is JSON in a string, held to the rule of the log's own JSON
  # (#102, #107): a repeated `type` would type a column by the first.
  key <- repeated_key(x[["schema"]])
  if (!is.null(key)) {
    bad_action(
      name,
      "metaData",
      sprintf(
        "whose `schemaString` has an object with the key %s twice",
        format_string(key)
      ),
      key = key
    )
  }
  fields <- if (is.list(x[["schema"]])) x[["schema"]][["fields"]]
  if (
    !is.list(x[["schema"]]) ||
      !identical(x[["schema"]][["type"]], "struct") ||
      !(is.list(fields) || (is.logical(fields) && !length(fields)))
  ) {
    bad_action(name, "metaData", "whose `schemaString` is not a struct")
  }
  x[["schema"]][["fields"]] <- as.list(fields)
  x
}

check_txn <- function(x, name) {
  if (
    !is.list(x) ||
      !is_string(x[["appId"]]) ||
      !nzchar(x[["appId"]]) ||
      !is_whole_or_marked(x[["version"]])
  ) {
    bad_action(
      name,
      "txn",
      "without an `appId` and a whole-number `version`",
      value = if (is.list(x)) written_value(x[["version"]])
    )
  }
  x
}

check_domain <- function(x, name) {
  if (
    !is.list(x) ||
      !is_string(x[["domain"]]) ||
      !nzchar(x[["domain"]]) ||
      !is_string(x[["configuration"]]) ||
      !(is.logical(x[["removed"]]) &&
        length(x[["removed"]]) == 1L &&
        !is.na(x[["removed"]]))
  ) {
    bad_action(
      name,
      "domainMetadata",
      "without a `domain`, a `configuration` and `removed`"
    )
  }
  x
}
