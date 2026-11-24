# Regression test for running subtransactions in a CSN xid snapshot
# (polar_csn_enable + polar_csn_xid_snapshot).
#
# polar_csnlog_get_running_xids() dropped running subxacts from the
# snapshot's running-xid list, so a concurrent reader classified a
# still-running subxact as aborted and HeapTupleSatisfiesMVCC() burned
# HEAP_XMIN_INVALID into its live tuple.  Once the subxact's parent
# committed, the row stayed invisible forever.
#
# r_bump commits an insert after the subxact got its xid, so the subxact
# xid falls inside the reader's [xmin, xmax) snapshot range and is looked
# up in the running-xid list.  r_scan runs while the subxact is still
# running (the row must be invisible, but not marked aborted); r_scan2
# runs after the commit and must see the row.

setup
{
	CREATE TABLE csn_subxact_visibility_t (i int);
	CREATE TABLE csn_subxact_dummy_t (i int);
}

teardown
{
	DROP TABLE csn_subxact_visibility_t;
	DROP TABLE csn_subxact_dummy_t;
}

session writer
step w_begin     { BEGIN; }
step w_savepoint { SAVEPOINT sp; }
step w_insert    { INSERT INTO csn_subxact_visibility_t VALUES (1); }
step w_commit    { COMMIT; }

session reader
setup { SET polar_csn_xid_snapshot = on; }
step r_bump  { INSERT INTO csn_subxact_dummy_t VALUES (1); }
step r_scan  { SELECT count(*) FROM csn_subxact_visibility_t; }
step r_scan2 { SELECT count(*) FROM csn_subxact_visibility_t; }

permutation "w_begin" "w_savepoint" "w_insert" "r_bump" "r_scan" "w_commit" "r_scan2"
