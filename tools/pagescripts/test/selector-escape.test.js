const test = require('node:test');
const assert = require('node:assert/strict');
const { page, call } = require('../harness');

test('choose-request-options escapes field ids with quotes or brackets when looking up labels', () => {
  const w = page(`
    <form data-ook-form="f0">
      <label for='opt-"del"'>Delete my data</label>
      <input type="checkbox" id='opt-"del"'>
      <label for='req[0]'>Request type</label>
      <select id='req[0]'>
        <option value="">Choose</option>
        <option value="del">Delete my personal information</option>
      </select>
    </form>
  `);
  const out = JSON.parse(call(w, 'choose-request-options', 'f0', false));
  assert.equal(out.chosen, 2);
  assert.equal(w.document.querySelector('input[type=checkbox]').checked, true);
  assert.equal(w.document.querySelector('select').value, 'del');
});

test('fill-live escapes field ids with quotes when reading label text', () => {
  const w = page(`
    <form data-ook-form="f0">
      <label for='dob-"1"'>Date of birth</label>
      <input type="text" id='dob-"1"' data-ook="f0-0" placeholder="DD/MM/YYYY">
    </form>
  `);
  const out = JSON.parse(call(w, 'fill-live', [{ name: 'f0-0', label: 'Date of birth', candidates: ['1985-03-14'] }], false));
  assert.equal(out.filled, 1);
  assert.equal(w.document.querySelector('[data-ook="f0-0"]').value, '14/03/1985');
});
