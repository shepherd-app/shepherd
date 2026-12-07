import "./hermetic-env.mjs";
import test from "node:test";
import assert from "node:assert/strict";
import { StringDecoder } from "node:string_decoder";
import { textLines } from "../../Extensions/shepherd-lines.mjs";

// A framer that rescans or recounts everything it already holds does work quadratic in the record, which
// at 8 MiB in small chunks takes minutes. The bound is generous: it fails that, never a busy machine.
for (const chunkSize of [1024, 65536, 8 * 1024 * 1024]) {
  test(`an 8 MiB record in chunks of ${chunkSize} characters is framed in linear time`, () => {
    const text = "a".repeat(8 * 1024 * 1024 - 1) + "\n";
    let measured = 0, delivered = 0;
    const read = textLines(line => { delivered++; assert.equal(line.length, text.length - 1); }, {
      limit: text.length, measure: part => { measured += part.length; return Buffer.byteLength(part); },
    });
    const started = performance.now();
    for (let i = 0; i < text.length; i += chunkSize) read(text.slice(i, i + chunkSize));
    assert.equal(delivered, 1);
    assert.ok(measured <= text.length - 1, "each character is measured at most once");
    assert.ok(performance.now() - started < 10_000, `took ${Math.round(performance.now() - started)} ms`);
  });
}

test("multiple records share a chunk without sharing the limit; CR and empty lines are untouched", () => {
  const lines = [];
  const read = textLines(line => lines.push(line), { limit: 4, onOverflow: () => assert.fail("per-record cap") });
  read("abc\n\n\r"); read("\nx\r\nz\ntail");
  assert.deepEqual(lines, ["abc", "", "\r", "x\r", "z"]);
});

test("the LF and CR count toward the exact character/byte cap and overflow fails once", () => {
  for (const [limit, measure] of [[4, text => text.length], [7, Buffer.byteLength]]) {
    const lines = []; let failures = 0;
    const read = textLines(line => lines.push(line), { limit, measure, onOverflow: () => failures++ });
    read("é"); read("😀"); read("\n");
    assert.deepEqual(lines, ["é😀"]);
    read("é😀\r"); read("\nignored\n"); read("\n");
    assert.equal(failures, 1);
    assert.deepEqual(lines, ["é😀"]);
  }
});

test("an unterminated oversized record fails immediately and never delivers later records", () => {
  let failures = 0;
  const read = textLines(() => assert.fail("oversized"), { limit: 3, onOverflow: () => failures++ });
  read("abc"); assert.equal(failures, 0);
  read("d"); assert.equal(failures, 1);
  read("\nok\n"); assert.equal(failures, 1);
});

test("a first-line consumer can stop on even an empty line, without parsing trailing records", () => {
  const lines = [];
  const read = textLines(line => { lines.push(line); return false; });
  read(""); read("\nother\n"); read("late\n");
  assert.deepEqual(lines, [""]);
});

test("the caller's streaming UTF-8 decoder survives every byte boundary; no EOF flush is invented", () => {
  const payload = Buffer.from(' {"text":"é😀雪"}\r\n\npartial');
  for (let split = 0; split <= payload.length; split++) {
    const decoder = new StringDecoder("utf8"), lines = [];
    const read = textLines(line => lines.push(line));
    read(decoder.write(payload.subarray(0, split)));
    read(decoder.write(payload.subarray(split)));
    assert.deepEqual(lines, [' {"text":"é😀雪"}\r', ""]);
  }
});
