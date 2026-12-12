'use strict';

const maxFileSize = 20 * 1024 * 1024;
const maxExpandedSize = 64 * 1024 * 1024;
const maxRows = 75000;
const maxColumns = 512;
const maxCells = 300000;
const ignoredNodes = ['dataValidations', 'drawing', 'legacyDrawing', 'extLst', 'conditionalFormatting', 'tableParts'];
const decoder = new TextDecoder('utf-8', {fatal: true});

function invalidArchive() {
  throw new Error('This workbook uses an unsupported or invalid Excel archive format.');
}

function worksheetColumn(letters) {
  let column = 0;
  for (const letter of letters) column = column * 26 + letter.charCodeAt(0) - 64;
  return column;
}

function inspectSheet(xml, totals) {
  for (const merge of xml.matchAll(/<(?:[\w.-]+:)?mergeCell(?=[\s/>])[^>]*>/g)) {
    const range = /\sref\s*=\s*["']([A-Z]+)(\d+):([A-Z]+)(\d+)["']/.exec(merge[0]);
    if (!range) invalidArchive();
    const [, firstColumn, firstRow, lastColumn, lastRow] = range;
    const startColumn = worksheetColumn(firstColumn);
    const endColumn = worksheetColumn(lastColumn);
    const startRow = Number(firstRow);
    const endRow = Number(lastRow);
    if (startRow < 1 || endRow < startRow || endRow > maxRows || endColumn < startColumn || endColumn > maxColumns) {
      throw new Error('The workbook contains an oversized merged range.');
    }
    totals.merged += (endColumn - startColumn + 1) * (endRow - startRow + 1);
    if (totals.merged > maxCells) throw new Error('The workbook contains too many merged cells.');
  }
  for (const row of xml.matchAll(/<(?:[\w.-]+:)?row(?=[\s/>])[^>]*>/g)) {
    const rowNumber = /\sr\s*=\s*["'](\d+)["']/.exec(row[0]);
    if (++totals.rows > maxRows || Number(rowNumber?.[1]) > maxRows) {
      throw new Error('The workbook has too many rows. Split it into smaller files.');
    }
  }
  for (const cell of xml.matchAll(/<(?:[\w.-]+:)?c(?=[\s/>])[^>]*>/g)) {
    const address = /\sr\s*=\s*["']([A-Z]+)(\d+)["']/.exec(cell[0]);
    if (++totals.cells > maxCells || (address && (worksheetColumn(address[1]) > maxColumns || Number(address[2]) > maxRows))) {
      throw new Error('The workbook has too many cells. Split it into smaller files.');
    }
  }
}

function inspectDefinedNames(xml) {
  let size = 0;
  for (const part of xml.matchAll(/<(?:[\w.-]+:)?definedName\s([^>]*)>([^<]*)<\//g)) {
    if (/\bname=["']_xlnm\.Print_(?:Area|Titles)["']/.test(part[1])) continue;
    const ranges = part[2].matchAll(/\$?([A-Z]{1,3})\$?(\d+)(?::\$?([A-Z]{1,3})\$?(\d+))?/g);
    for (const [, firstColumn, firstRow, lastColumn = firstColumn, lastRow = firstRow] of ranges) {
      size += (Math.abs(worksheetColumn(lastColumn) - worksheetColumn(firstColumn)) + 1)
        * (Math.abs(Number(lastRow) - Number(firstRow)) + 1);
      if (size > maxCells) throw new Error('The workbook contains an oversized named range.');
    }
  }
}

async function unpack(raw, method, expected) {
  if (method === 0 && raw.length === expected) return raw;
  if (method !== 8) invalidArchive();
  const reader = new Blob([raw]).stream().pipeThrough(new DecompressionStream('deflate-raw')).getReader();
  const bytes = new Uint8Array(expected);
  let written = 0;
  try {
    for (;;) {
      const {value, done} = await reader.read();
      if (done) break;
      if (value.length > expected - written) {
        await reader.cancel();
        invalidArchive();
      }
      bytes.set(value, written);
      written += value.length;
    }
  } finally {
    reader.releaseLock();
  }
  if (written !== expected) invalidArchive();
  return bytes;
}

async function inspectWorkbook(buffer) {
  const bytes = new Uint8Array(buffer);
  const view = new DataView(buffer);
  const u16 = at => view.getUint16(at, true);
  const u32 = at => view.getUint32(at, true);
  if (bytes.length < 22 || bytes.length > maxFileSize) invalidArchive();
  const first = Math.max(0, bytes.length - 65557);
  let end = bytes.length - 22;
  while (end >= first && (u32(end) !== 0x06054b50 || end + 22 + u16(end + 20) !== bytes.length)) end--;
  if (end < first || u16(end + 4) || u16(end + 6)) invalidArchive();
  const entries = u16(end + 10);
  const start = u32(end + 16);
  if (!entries || entries > 1024 || entries !== u16(end + 8) || start + u32(end + 12) !== end) invalidArchive();

  const names = new Set();
  const totals = {rows: 0, cells: 0, merged: 0};
  let expanded = 0;
  let offset = start;
  for (let i = 0; i < entries; i++) {
    if (offset + 46 > end || u32(offset) !== 0x02014b50) invalidArchive();
    const flags = u16(offset + 8);
    const method = u16(offset + 10);
    const compressed = u32(offset + 20);
    const expected = u32(offset + 24);
    const nameLength = u16(offset + 28);
    const local = u32(offset + 42);
    const next = offset + 46 + nameLength + u16(offset + 30) + u16(offset + 32);
    if (next > end || local + 30 > start || flags & 1 || u32(local) !== 0x04034b50 || u16(local + 8) !== method) invalidArchive();
    const name = decoder.decode(bytes.subarray(offset + 46, offset + 46 + nameLength));
    const localNameLength = u16(local + 26);
    const data = local + 30 + localNameLength + u16(local + 28);
    if (data + compressed > start || name !== decoder.decode(bytes.subarray(local + 30, local + 30 + localNameLength))
        || names.has(name) || name.includes('..') || name.includes(String.fromCharCode(92)) || name.startsWith('/') || /vbaProject/i.test(name)) invalidArchive();
    names.add(name);
    offset = next;
    expanded += expected;
    if (expanded > maxExpandedSize) throw new Error('The workbook expands beyond the import size limit.');
    const raw = await unpack(bytes.subarray(data, data + compressed), method, expected);
    if (!/\.(?:xml|rels)$/i.test(name)) continue;
    const xml = decoder.decode(raw);
    if (/<!DOCTYPE|<!ENTITY/i.test(xml) || (name === '[Content_Types].xml' && /macroEnabled/i.test(xml))) invalidArchive();
    if (/^xl\/worksheets\/sheet\d+\.xml$/i.test(name)) inspectSheet(xml, totals);
    if (name === 'xl/workbook.xml') inspectDefinedNames(xml);
  }
  if (offset !== end || !names.has('[Content_Types].xml') || !names.has('xl/workbook.xml')) invalidArchive();
}

self.onmessage = async ({data}) => {
  try {
    if (data?.action === 'write') {
      importScripts('./vendor/exceljs-4.4.0.min.js');
      const workbook = new self.ExcelJS.Workbook();
      for (const sheet of data.model.worksheets) sheet.mergeCells = sheet.merges;
      workbook.model = data.model;
      const output = await workbook.xlsx.writeBuffer();
      const bytes = ArrayBuffer.isView(output)
        ? output.buffer.slice(output.byteOffset, output.byteOffset + output.byteLength)
        : output;
      self.postMessage({bytes}, [bytes]);
      return;
    }
    await inspectWorkbook(data);
    importScripts('./vendor/exceljs-4.4.0.min.js');
    let workbook = new self.ExcelJS.Workbook();
    try {
      await workbook.xlsx.load(data, {ignoreNodes: ignoredNodes});
    } catch (error) {
      if (error.message !== 'Cannot merge already merged cells') throw error;
      workbook = new self.ExcelJS.Workbook();
      await workbook.xlsx.load(data, {ignoreNodes: [...ignoredNodes, 'mergeCells']});
    }
    const model = workbook.model;
    if (!model.worksheets.length) throw new Error('The workbook contains no worksheets.');
    // Only worksheet values and their styles are needed by the import forms.
    model.definedNames = [];
    model.media = [];
    for (const sheet of model.worksheets) {
      sheet.media = [];
      sheet.mergeCells = sheet.merges;
    }
    self.postMessage({model});
  } catch (error) {
    self.postMessage({error: error.message || 'The workbook could not be read.'});
  }
};
