"use strict";
// Builds replies in the Redis wire format.
//
// Every string in this server is "latin1": one char per byte, so any bytes a
// client sends come back out exactly as they went in. Replies are built as
// latin1 strings too and written to the socket with that encoding.

const simple = (text) => `+${text}\r\n`;
const error = (message) => `-${message}\r\n`;
const integer = (value) => `:${value}\r\n`;

const NULL_BULK = "$-1\r\n";
const NULL_ARRAY = "*-1\r\n";
const EMPTY_ARRAY = "*0\r\n";
const OK = simple("OK");

function bulk(text) {
  return text === null || text === undefined ? NULL_BULK : `$${text.length}\r\n${text}\r\n`;
}

/** items are already-encoded replies. */
function array(items) {
  return `*${items.length}\r\n${items.join("")}`;
}

/** An array of bulk strings, which is also exactly how a command looks on the wire. */
function bulkArray(items) {
  return array(items.map(bulk));
}

function isError(reply) {
  return typeof reply === "string" && reply.length > 0 && reply[0] === "-";
}

module.exports = { simple, error, integer, bulk, array, bulkArray, isError, NULL_BULK, NULL_ARRAY, EMPTY_ARRAY, OK };
