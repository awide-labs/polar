/* src/test/modules/test_polar_np_memory/test_polar_np_memory--1.0.sql */

-- complain if script is sourced in psql, rather than via CREATE EXTENSION
\echo Use "CREATE EXTENSION test_polar_np_memory" to load this file. \quit

CREATE FUNCTION test_polar_np_repalloc(
    OUT path text,
    OUT moved bool,
    OUT intact bool
)
RETURNS SETOF record
AS 'MODULE_PATHNAME' LANGUAGE C;

CREATE FUNCTION test_polar_np_reset(
    OUT path text,
    OUT emptied bool
)
RETURNS SETOF record
AS 'MODULE_PATHNAME' LANGUAGE C;
