# Values in the log, typed by the table's schema (design section 7):
# partition values (strings in `add.partitionValues`) and statistics (the
# `stats` JSON string).

# ---- schema --------------------------------------------------------------

# The top-level fields of the snapshot's schema.
schema_fields <- function(tbl) {
  tbl$metadata[["schema"]][["fields"]]
}

field_name <- function(field) {
  if (is.list(field) && is_string(field[["name"]])) {
    field[["name"]]
  } else {
    NA_character_
  }
}

# The field of `fields` whose logical name is `col`, or NULL when none is.
field_by_name <- function(fields, col) {
  fields[[match(col, vapply(fields, field_name, ""))]]
}

# A field's name in the data files: its column mapping physical name when the
# table maps columns, its name otherwise. snapshot_build() has checked that
# every field has one in name mode (check_physical_names(), #77).
field_physical <- function(field, mode) {
  if (mode == "none") {
    return(field_name(field))
  }
  field_physical_name(field)
}

# A field's `delta.columnMapping.physicalName`, or NA when it has none (no
# metadata object, no such key, or not a non-empty string).
field_physical_name <- function(field) {
  md <- if (is.list(field)) field[["metadata"]]
  physical <- if (is.list(md)) md[["delta.columnMapping.physicalName"]]
  if (is_string(physical) && nzchar(physical)) physical else NA_character_
}

# "long", "decimal(10,2)", or "struct", "array", "map" for a nested type.
field_type <- function(field) {
  type <- field[["type"]]
  if (is_string(type)) {
    return(type)
  }
  if (is.list(type) && is_string(type[["type"]])) {
    return(type[["type"]])
  }
  NA_character_
}

# ---- text to typed values ------------------------------------------------

# "2024-01-05 10:00:00", "2024-01-05T10:00:00.123456Z" or with an offset
# ("+01:00"), as POSIXct in UTC, to the microsecond (digits past it are
# dropped, #118). `NA` for a value that
# is not a time: a calendar date that does not exist, an hour past 23, a
# minute or second past 59, an offset past 18:00 or with minutes past 59.
# The one parser for partition values (checked at open with it), statistics
# and filter literals (#53).
#
# The value is the double qio reads for the same instant: the whole count of
# microseconds, rounded once to a double, divided by 1e6 (#54). Adding a
# separately rounded fraction to whole seconds differs from it near the
# epoch.
parse_time_text <- function(x, zone = TRUE) {
  re <- paste0(
    "^([0-9]{4,})-([0-9]{1,2})-([0-9]{1,2})[ T]([0-9]{1,2}):([0-9]{2}):([0-9]{2})",
    "([.][0-9]{1,9})?",
    if (zone) "(Z|[+-][0-9]{2}:?[0-9]{2})?" else "()",
    "$"
  )
  out <- rep(NA_real_, length(x))
  ok <- !is.na(x) & grepl(re, x)
  if (any(ok)) {
    y <- x[ok]
    part <- function(i) sub(re, sprintf("\\%d", as.integer(i)), y)
    days <- as.numeric(parse_date_text(sprintf(
      "%s-%s-%s",
      part(1),
      part(2),
      part(3)
    )))
    h <- as.numeric(part(4))
    m <- as.numeric(part(5))
    sec <- as.numeric(part(6))
    # Fraction digits past the microsecond are dropped, as deltalake drops
    # them (#118): rounding moved a partition value to another
    # microsecond, and .9999995 and up to the next second.
    frac <- substr(paste0(sub("^[.]", "", part(7)), "000000"), 1L, 6L)
    us <- as.numeric(frac)
    off <- part(8)
    off_h <- off_m <- rep(0, length(y))
    sign <- rep(1, length(y))
    has_off <- nzchar(off) & off != "Z"
    if (any(has_off)) {
      o <- gsub(":", "", off[has_off], fixed = TRUE)
      sign[has_off] <- ifelse(startsWith(o, "-"), -1, 1)
      off_h[has_off] <- as.numeric(substr(o, 2L, 3L))
      off_m[has_off] <- as.numeric(substr(o, 4L, 5L))
    }
    valid <- !is.na(days) &
      h <= 23 &
      m <= 59 &
      sec <= 59 &
      off_h <= 18 &
      off_m <= 59 &
      !(off_h == 18 & off_m > 0) &
      us < 1e6
    whole <- days *
      86400 +
      h * 3600 +
      m * 60 +
      sec -
      sign * (off_h * 3600 + off_m * 60)
    value <- micros_seconds(whole, us)
    value[!valid] <- NA_real_
    out[ok] <- value
  }
  structure(out, class = c("POSIXct", "POSIXt"), tzone = "UTC")
}

# `whole` seconds and `us` microseconds (0 to 999999) as the double
# (whole * 1e6 + us) / 1e6, where the count of microseconds is rounded to a
# double once, exactly as a 64-bit count converted to double would be.
# `whole` is split at 2^20 so that both products are exact: the count is
# then the sum of two exact doubles, rounded once.
micros_seconds <- function(whole, us) {
  hi <- floor(whole / 2^20)
  lo <- whole - hi * 2^20
  ((hi * 1e6) * 2^20 + (lo * 1e6 + us)) / 1e6
}

# "2024-01-05" as a Date; NA for text that is not a date of the calendar.
parse_date_text <- function(x) {
  out <- rep(NA_real_, length(x))
  ok <- !is.na(x) & grepl("^[0-9]{4}-[0-9]{1,2}-[0-9]{1,2}$", x)
  if (any(ok)) {
    y <- x[ok]
    d <- as.Date(y, format = "%Y-%m-%d")
    # as.Date() reads only what the format matches; the day it gives must be
    # the one written.
    parts <- strsplit(y, "-", fixed = TRUE)
    same <- !is.na(d) &
      vapply(
        seq_along(y),
        function(i) {
          lt <- as.POSIXlt(d[i])
          p <- as.integer(parts[[i]])
          lt$year + 1900L == p[1L] && lt$mon + 1L == p[2L] && lt$mday == p[3L]
        },
        NA
      )
    out[ok] <- ifelse(same, as.numeric(d), NA_real_)
  }
  structure(out, class = "Date")
}

# Partition values (character, NA for null) of one column as its Delta type
# says (the protocol's "Partition Value Serialization"): integers (`byte`,
# `short`) and doubles (`integer`, which an R integer cannot hold at -2^31,
# `float`, rounded through single precision as a float data column is
# (#118), `double`), logicals, Dates and POSIXct; `long` as 64-bit values
# (int64.R); decimals, strings and binary as their text; `void` as NA
# (#133). snapshot_build()
# has checked every live value against its type (check_partition_values()),
# so a value that does not parse here is a corrupt log.
parse_partition_values <- function(x, type, int64, column) {
  what <- sprintf("partition column %s", format_string(column))
  out <- switch(
    type,
    byte = ,
    short = suppressWarnings(as.integer(x)),
    integer = whole_double(x),
    long = int64_values(
      lapply(x, function(v) {
        if (is.na(v)) NA else make_marked(sub("^[+]", "", v))
      }),
      int64,
      what
    ),
    float = float_double(partition_double(x)),
    double = partition_double(x),
    boolean = ifelse(is.na(x), NA, tolower(x) == "true"),
    void = rep(NA, length(x)),
    date = parse_date_text(x),
    timestamp = parse_time_text(x, zone = TRUE),
    timestamp_ntz = parse_time_text(x, zone = FALSE),
    x
  )
  bad <- !is.na(x) &
    is.na(out) &
    !(type %in% c("float", "double") & is.nan(double_special(x)))
  if (any(bad)) {
    zulake_abort(
      "corrupt_log",
      sprintf(
        "partition value %s of column %s is not a %s.",
        format_string(x[bad][1L]),
        format_string(column),
        type
      ),
      column = column
    )
  }
  out
}

# 32-bit integers as doubles: an R integer cannot hold -2^31.
# A whole-number statistic as a double: its text read by integer_token()
# (int64.R), so that every spelling of a whole number gives it exactly; NA
# for any other text.
token_double <- function(x) {
  as.numeric(integer_token(as.character(x)))
}

whole_double <- function(x) {
  out <- suppressWarnings(as.numeric(x))
  out[!is.na(out) & out != trunc(out)] <- NA
  out
}

partition_double <- function(x) {
  out <- text_double(x)
  special <- double_special(x)
  out[!is.na(special) | is.nan(special)] <- special[
    !is.na(special) | is.nan(special)
  ]
  out
}

# Doubles rounded to the nearest single-precision float, as the double qio
# returns for a FLOAT column holds it: past the float range to an infinity,
# below it to zero, NaN, infinities and the sign of zero kept (#118). The
# text was rounded to a double first, so a value within half a double step
# of a point halfway between two floats can round the other way from a
# direct parse to a float, as deltalake makes; the difference is one float
# step, in rare values, and documented in design section 4.2.
float_double <- function(x) {
  ok <- !is.na(x)
  if (any(ok)) {
    x[ok] <- readBin(
      writeBin(x[ok], raw(), size = 4L),
      "double",
      n = sum(ok),
      size = 4L
    )
  }
  x
}

# A float or double statistic: decimal text as the nearest double
# (text_double()), any other text as as.numeric() reads it ("NaN", "Inf"),
# where there is no rounding to get wrong.
stats_double <- function(text) {
  out <- text_double(text)
  other <- !is.na(text) & is.na(out)
  out[other] <- suppressWarnings(as.numeric(text[other]))
  out
}

# Inf, -Inf or NaN for the spellings of an infinity or NaN that Rust's f64
# parser takes (deltalake writes "inf", "-inf" and "NaN"; Spark "Infinity"
# and "NaN"): "inf", "infinity" or "nan" in any case, with an optional sign.
# NA for anything else (#67).
double_special <- function(x) {
  word <- tolower(sub("^[+-]", "", x))
  out <- rep(NA_real_, length(x))
  inf <- !is.na(word) & word %in% c("inf", "infinity")
  out[inf] <- ifelse(startsWith(x[inf], "-"), -Inf, Inf)
  out[!is.na(word) & word == "nan"] <- NaN
  out
}

# The typed partition values of `actions` (add or remove actions), one
# column per partition column, by logical name, as a data frame.
partition_table <- function(actions, tbl, int64) {
  columns <- tbl$metadata[["partitionColumns"]]
  types <- column_types(tbl)
  out <- list()
  for (col in columns) {
    out[[col]] <- parse_partition_values(
      partition_raw(actions, tbl, col),
      types[[col]],
      int64,
      col
    )
  }
  new_data_frame(out, length(actions))
}

# The partition values of column `col` in `actions` as the log writes them,
# NA for null (an empty string or a missing key).
partition_raw <- function(actions, tbl, col) {
  field <- field_by_name(schema_fields(tbl), col)
  key <- field_physical(field, tbl$column_mapping)
  vapply(
    actions,
    function(a) {
      v <- a[["partitionValues"]][[key]]
      if (is.null(v) || !nzchar(v)) NA_character_ else v
    },
    "",
    USE.NAMES = FALSE
  )
}

# Partition columns `columns` of `actions` typed as a read returns them,
# as a data column of the same type reads (#118): as partition_table() does,
# except that a decimal of precision 15 or less is a double (design section
# 7), an `integer` is an R integer, with -2^31 as NA and qio's warning for
# it, and a `binary` value is a raw vector of the UTF-8 bytes of its text
# (as deltalake and Spark read it), NULL for null.
partition_read_table <- function(actions, tbl, int64, columns) {
  types <- column_types(tbl)
  out <- list()
  for (col in columns) {
    raw <- partition_raw(actions, tbl, col)
    type <- types[[col]]
    ps <- decimal_ps(type)
    out[col] <- list(
      if (!is.null(ps) && ps[["precision"]] <= max_double_precision) {
        as.numeric(raw)
      } else if (type == "binary") {
        lapply(raw, function(v) if (is.na(v)) NULL else charToRaw(enc2utf8(v)))
      } else if (type == "integer") {
        integer_values(parse_partition_values(raw, type, int64, col), col)
      } else {
        parse_partition_values(raw, type, int64, col)
      }
    )
  }
  new_data_frame(out, length(actions))
}

# 32-bit values held as doubles, as R integers: -2^31, which R keeps for
# NA, becomes NA with the warning qio gives for the same value in a data
# column.
integer_values <- function(x, column) {
  lost <- x %in% -2147483648
  if (any(lost)) {
    warning(
      sprintf(
        paste(
          "Some INT32 values in column '%s' were coerced to NA because R's",
          "integer type reserves -2147483648 as its missing value."
        ),
        column
      ),
      call. = FALSE
    )
    x[lost] <- NA
  }
  as.integer(x)
}

# Row `i` of a data frame of typed columns, as a named list of scalars.
frame_row <- function(df, i) {
  out <- lapply(df, function(col) col[i])
  if (!length(out)) named_list() else out
}

# ---- statistics ----------------------------------------------------------

# The `stats` string of each of `actions`, NA where a file has none.
file_stats_text <- function(actions) {
  vapply(
    actions,
    function(a) {
      s <- a[["stats"]]
      if (is_string(s)) s else NA_character_
    },
    "",
    USE.NAMES = FALSE
  )
}

# `stats` strings (NA where a file has none) parsed with every number kept
# as text (int64.R). A string that is not JSON, or holds an object with a
# key twice (#107, the rule of the log's own JSON), is a corrupt log.
parse_stats <- function(stats, paths) {
  out <- vector("list", length(stats))
  have <- !is.na(stats)
  if (!any(have)) {
    return(out)
  }
  marked <- mark_numbers(stats[have], all = TRUE)
  idx <- which(have)
  for (k in seq_along(idx)) {
    i <- idx[k]
    x <- tryCatch(
      seal_marks(zujson::json_parse(marked[k], simplify = FALSE)),
      zujson_error = function(e) {
        zulake_abort(
          "corrupt_log",
          sprintf(
            "the statistics of file %s are not valid JSON: %s",
            format_string(paths[i]),
            conditionMessage(e)
          ),
          file = paths[i],
          parent = e
        )
      }
    )
    if (!is.list(x) || (length(x) && is.null(names(x)))) {
      zulake_abort(
        "corrupt_log",
        sprintf(
          "the statistics of file %s are not a JSON object.",
          format_string(paths[i])
        ),
        file = paths[i]
      )
    }
    key <- repeated_key(x)
    if (!is.null(key)) {
      zulake_abort(
        "corrupt_log",
        sprintf(
          "the statistics of file %s have an object with the key %s twice.",
          format_string(paths[i]),
          format_string(key)
        ),
        file = paths[i],
        key = key
      )
    }
    out[[i]] <- x
  }
  out
}

# One statistics object (`minValues`, `maxValues` or `nullCount`) with its
# keys turned from physical to logical names and its values typed by the
# schema: `kind = "value"` types each leaf by its column, `kind = "count"`
# reads every leaf as a 64-bit count. Decimals stay their JSON text (D10).
# A `long` value the `int64` mode cannot hold is NA when `skipped` is an
# environment, recorded there as `skipped$values[[column]]`; `prefix` is the
# column path of a nested object.
stats_object <- function(
  x,
  fields,
  mode,
  kind,
  int64,
  what,
  skipped = NULL,
  prefix = ""
) {
  if (is.null(x)) {
    return(NULL)
  }
  if (!is.list(x) || (length(x) && is.null(names(x)))) {
    zulake_abort("corrupt_log", sprintf("%s is not a JSON object.", what))
  }
  if (!length(x)) {
    return(named_list())
  }
  physical <- vapply(fields, field_physical, "", mode = mode)
  out <- vector("list", length(x))
  out_names <- names(x)
  for (j in seq_along(x)) {
    i <- match(names(x)[j], physical)
    field <- if (!is.na(i)) fields[[i]]
    if (!is.null(field)) {
      out_names[j] <- field_name(field)
    }
    v <- x[[j]]
    leaf_what <- sprintf("%s of column %s", what, format_string(out_names[j]))
    sub_fields <- if (
      !is.null(field) && identical(field_type(field), "struct")
    ) {
      field[["type"]][["fields"]]
    }
    if (is.list(v) && !is.null(names(v))) {
      out[j] <- list(stats_object(
        v,
        sub_fields %||% list(),
        mode,
        kind,
        int64,
        leaf_what,
        skipped,
        paste0(prefix, out_names[j], ".")
      ))
    } else if (kind == "count") {
      out[j] <- list(int64_values(list(v), int64, leaf_what))
    } else {
      type <- if (is.null(field)) NA_character_ else field_type(field)
      out[j] <- list(
        if (identical(type, "long") && is.environment(skipped)) {
          tryCatch(
            stats_leaf(v, type, int64, leaf_what),
            zulake_error_int64 = function(e) {
              column <- paste0(prefix, out_names[j])
              if (is.null(skipped$values[[column]])) {
                skipped$values[[column]] <- e$value
                skipped$paths[[column]] <- skipped$path
              }
              if (int64 == "integer64") bit64::as.integer64(NA) else NA_real_
            }
          )
        } else {
          stats_leaf(v, type, int64, leaf_what)
        }
      )
    }
  }
  names(out) <- out_names
  out
}

stats_leaf <- function(v, type, int64, what) {
  text <- if (is_marked(v)) marked_text(v) else v
  if (is.null(v)) {
    text <- NA
  }
  if (is.na(type)) {
    # A key the schema does not have: numbers as numbers, the rest as given.
    if (is_marked(v)) {
      return(
        if (grepl("^-?[0-9]+$", text)) {
          int64_values(list(v), int64, what)
        } else {
          text_double(text)
        }
      )
    }
    return(if (is.null(v)) NA else unmark_tree(v, int64, what))
  }
  if (grepl("^decimal", type)) {
    return(if (is.na(text)) NA_character_ else as.character(text))
  }
  out <- switch(
    type,
    # A whole number in any spelling, as `long` reads one (#128): "3e0" is
    # 3, and "1.5" no byte.
    byte = ,
    short = suppressWarnings(as.integer(token_double(text))),
    integer = token_double(text),
    long = int64_values(list(v), int64, what),
    float = ,
    double = stats_double(as.character(text)),
    date = parse_date_text(as.character(text)),
    timestamp = parse_time_text(as.character(text), zone = TRUE),
    timestamp_ntz = parse_time_text(as.character(text), zone = FALSE),
    return(if (is.null(v)) NA else unmark_tree(v, int64, what))
  )
  if (!is.na(text) && is.na(out)) {
    zulake_abort(
      "corrupt_log",
      sprintf(
        "%s is %s, which is not a %s.",
        what,
        format_string(as.character(text)),
        type
      )
    )
  }
  out
}
