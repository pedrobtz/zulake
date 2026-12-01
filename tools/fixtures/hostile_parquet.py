"""Hostile logs that need a Parquet writer: checkpoints each broken in one way.

    Rscript tools/fixtures/hostile.R                                # first
    (cd tools/oracle && uv run --frozen python ../fixtures/hostile_parquet.py)

hostile.R writes every other hostile log and empties
tests/testthat/fixtures/hostile/ first, so this runs after it and before
pack.py. pyarrow (the version tools/oracle/uv.lock pins) rewrites a
checkpoint of a copied fixture table; the same inputs give the same bytes,
so .github/workflows/oracle.yaml reruns it and fails on any diff. The
changes are listed in tests/testthat/fixtures/PROVENANCE.md; change both
together.
"""

import shutil
from pathlib import Path

import pyarrow as pa
import pyarrow.parquet as pq

ROOT = Path(__file__).resolve().parents[2]
FIXTURES = ROOT / "tests" / "testthat" / "fixtures"
TABLES = FIXTURES / "tables"
HOSTILE = FIXTURES / "hostile"


def copy_table(source, name):
    src = TABLES / source
    dest = HOSTILE / name
    assert src.is_dir(), src
    if dest.exists():
        shutil.rmtree(dest)
    shutil.copytree(src, dest)
    return dest


def checkpoint_map_repeated_key():
    # The first add of zl-checkpoint-no-last's checkpoint at version 2 gets
    # a partitionValues MAP that holds the key "x" twice: a Parquet MAP is
    # a list of pairs, and nothing in Parquet stops a key repeating (#108).
    d = copy_table("zl-checkpoint-no-last", "checkpoint-map-repeated-key")
    f = d / "_delta_log" / "00000000000000000002.checkpoint.parquet"
    table = pq.read_table(f)
    adds = table.column("add").to_pylist()
    first = next(i for i, a in enumerate(adds) if a is not None)
    assert adds[first]["partitionValues"] == []
    adds[first]["partitionValues"] = [("x", "1"), ("x", "2")]
    j = table.schema.get_field_index("add")
    column = pa.array(adds, type=table.schema.field(j).type)
    table = table.set_column(j, table.schema.field(j), column)
    pq.write_table(table, f, compression="NONE")


def rewrite_checkpoint(name, change, schema=lambda s: s):
    # zl-checkpoint-no-last's checkpoint at version 2, its rows passed
    # through `change` (a function of the list of rows) and written again
    # with its schema passed through `schema` (#129). Commits 0 to 3 are
    # all in the log.
    d = copy_table("zl-checkpoint-no-last", name)
    f = d / "_delta_log" / "00000000000000000002.checkpoint.parquet"
    table = pq.read_table(f)
    rows = change(table.to_pylist())
    out = pa.Table.from_pylist(rows, schema=schema(table.schema))
    pq.write_table(out, f, compression="NONE")


def nullable_add_path(schema):
    # The schema with the add struct's `path` nullable, so a null can be
    # written where the writer declared none.
    j = schema.get_field_index("add")
    add = schema.field(j)
    fields = [f.with_nullable(True) if f.name == "path" else f for f in add.type]
    return schema.set(j, add.with_type(pa.struct(fields)))


def checkpoint_add_null_path():
    # The first add's path is null: an add the protocol requires a path of.
    def change(rows):
        first = next(r for r in rows if r["add"] is not None)
        first["add"]["path"] = None
        return rows
    rewrite_checkpoint("checkpoint-add-null-path", change, nullable_add_path)


def checkpoint_two_protocols():
    # A second protocol row, reader 1 and writer 3, after the first.
    def change(rows):
        at = next(i for i, r in enumerate(rows) if r["protocol"] is not None)
        extra = {k: None for k in rows[at]}
        extra["protocol"] = dict(rows[at]["protocol"], minWriterVersion=3)
        return rows[: at + 1] + [extra] + rows[at + 1 :]
    rewrite_checkpoint("checkpoint-two-protocols", change)


def checkpoint_no_rows():
    # No row at all: no protocol and no metaData.
    rewrite_checkpoint("checkpoint-no-rows", lambda rows: [])


def main():
    assert HOSTILE.is_dir(), "run tools/fixtures/hostile.R first"
    checkpoint_map_repeated_key()
    checkpoint_add_null_path()
    checkpoint_two_protocols()
    checkpoint_no_rows()
    print("wrote 4 Parquet hostile fixtures")


if __name__ == "__main__":
    main()
