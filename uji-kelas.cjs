// Uji urutan kelas dan usulan naik kelas. Jalankan: node uji-kelas.cjs
const assert = require("node:assert"), fs = require("node:fs"), path = require("node:path");
const app = fs.readFileSync(path.join(__dirname, "web/app.js"), "utf8");
const potong = (re) => { const m = re.exec(app); assert(m, "Tidak ditemukan di app.js: " + re); return m[0]; };
const { urutKelas, usulKelas } = new Function(
  potong(/const POLA_KELAS[\s\S]*?const urutKelas.*/) + "\n" + potong(/function usulKelas[\s\S]*?\n  }/) + "\nreturn { urutKelas, usulKelas };")();
const lulus = "LULUS " + new Date().getFullYear();

for (const [lama, baru] of [["VII-2", "VIII-2"], ["VIII-2", "IX-2"], ["IX-2", lulus], ["VII", "VIII"], ["vii a", "VIII a"], ["VIIA", "VIIIA"],
  ["7-1", "8-1"], ["8A", "9A"], ["9A", lulus], ["X-2", ""], ["10", ""], ["75", ""], [lulus, ""]])
  assert.strictEqual(usulKelas(lama), baru, lama);
assert.deepStrictEqual(["LULUS 2026", "IX-1", "VIII-1", "VII-10", "VII-2"].sort(urutKelas), ["VII-2", "VII-10", "VIII-1", "IX-1", "LULUS 2026"]);
assert.deepStrictEqual(["9A", "7B", "8A", "7A"].sort(urutKelas), ["7A", "7B", "8A", "9A"]);
console.log("SEMUA UJI LULUS");
