# Argument checks, small predicates and package-wide helpers.

`%||%` <- function(x, y) if (is.null(x)) y else x

# A data frame from a named list of columns, with `n` rows (by default the
# length of the first column, 0 when there is none).
new_data_frame <- function(
  cols,
  n = if (length(cols)) length(cols[[1L]]) else 0L
) {
  structure(
    cols,
    names = names(cols) %||% character(),
    class = "data.frame",
    row.names = .set_row_names(n)
  )
}

# An empty named list.
named_list <- function() structure(list(), names = character())

# Largest whole number a double holds exactly together with its neighbours:
# versions and timestamps are doubles, exact below 2^53 (design section 7).
max_exact <- 2^53 - 1

is_string <- function(x) {
  is.character(x) && length(x) == 1L && !is.na(x)
}

is_number <- function(x) {
  is.numeric(x) &&
    !inherits(x, c("factor", "POSIXt", "Date")) &&
    length(x) == 1L &&
    !is.na(x)
}

is_whole <- function(x) {
  is_number(x) && is.finite(x) && x == trunc(x)
}

check_string <- function(x, arg) {
  if (!is_string(x) || !nzchar(x)) {
    zulake_abort(
      "argument",
      sprintf("`%s` must be a single non-empty string.", arg)
    )
  }
  invisible(x)
}

# A number argument as a double: an integer64 converted exactly, or Inf
# past 2^53 - 1, where a double is no longer exact, so that every check
# refuses it; anything else as given. seq_len() and arithmetic read an
# integer64's bits as a double, so none reaches them (#60).
arg_number <- function(x) {
  if (!inherits(x, "integer64")) {
    return(x)
  }
  if (length(x) != 1L || is.na(x)) {
    return(NA_real_)
  }
  text <- as.character(x)
  if (integer_past_exact(text)) Inf else as.numeric(text)
}

# Doubles from decimal text (`[+-]digits[.digits][e[+-]n]`, either side of
# the point may be empty, not both), each the double nearest to the text's
# value on every platform; NA for NA or any other text. as.numeric() is not
# that: R_strtod() accumulates the digits in a long double, which on arm64
# macOS is a double, and scales them by powers of ten, so text of more than
# 15 digits or with a large exponent can come out a double step off, and
# off differently by platform ("3.4028234663852886e+38", the largest float,
# is one step above it on arm64 macOS). zujson's parser (yyjson) rounds
# correctly, so the text is rewritten as JSON numbers and parsed there.
text_double <- function(x) {
  out <- rep(NA_real_, length(x))
  pattern <- "^([+-]?)([0-9]*)(?:[.]([0-9]*))?([eE][+-]?[0-9]+)?$"
  ok <- !is.na(x) & grepl(pattern, x, perl = TRUE) & grepl("[0-9]", sub("[eE].*", "", x))
  if (!any(ok)) {
    return(out)
  }
  y <- x[ok]
  part <- function(i) sub(pattern, sprintf("\\%d", as.integer(i)), y, perl = TRUE)
  neg <- part(1) == "-"
  int <- sub("^0+", "", part(2))
  int[!nzchar(int)] <- "0"
  frac <- part(3)
  json <- paste0(
    ifelse(neg, "-", ""),
    int,
    ifelse(nzchar(frac), paste0(".", frac), ""),
    part(4)
  )
  value <- as.double(unlist(zujson::json_parse(
    paste0("[", paste(json, collapse = ","), "]")
  )))
  # The sign of a zero, which yyjson drops for "-0" and an underflow.
  value[neg & value == 0] <- -0
  out[ok] <- value
  out
}

# A version argument: NULL, or one whole number from 0 to 2^53 - 1.
check_version <- function(version, arg = "version", null = TRUE) {
  if (is.null(version) && null) {
    return(NULL)
  }
  version <- if (!is.null(version)) arg_number(version)
  if (!is_whole(version) || version < 0 || version > max_exact) {
    zulake_abort(
      "argument",
      sprintf(
        "`%s` must be %sa single whole number from 0 to 2^53 - 1.",
        arg,
        if (null) "NULL or " else ""
      )
    )
  }
  as.numeric(version)
}

# A timestamp argument: NULL, or one POSIXct that is not NA.
check_timestamp <- function(timestamp) {
  if (is.null(timestamp)) {
    return(NULL)
  }
  if (
    !inherits(timestamp, "POSIXct") ||
      length(timestamp) != 1L ||
      !is.finite(unclass(timestamp))
  ) {
    zulake_abort(
      "argument",
      "`timestamp` must be NULL or a single POSIXct date-time."
    )
  }
  timestamp
}

check_table <- function(tbl) {
  if (!inherits(tbl, "zulake_table")) {
    zulake_abort("argument", "`tbl` must be a table snapshot from lake_open().")
  }
  invisible(tbl)
}
