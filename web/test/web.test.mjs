// Drives the web interface with a headless browser, against the bookstore
// example. Needs bin/prostore, crystal and a Chrome. SHOTS=directory keeps
// pictures of the pages.
import assert from "node:assert/strict"
import { execFileSync, spawn } from "node:child_process"
import { mkdtempSync, readFileSync, readdirSync, rmSync } from "node:fs"
import { tmpdir } from "node:os"
import { join } from "node:path"
import { after, afterEach, before, beforeEach, test } from "node:test"
import puppeteer from "puppeteer-core"

const root = new URL("../..", import.meta.url).pathname
const directory = mkdtempSync(join(tmpdir(), "prostore-web-"))
const database = join(directory, "bookstore.sqlite3")
const chrome = process.env.CHROME ?? execFileSync("sh", ["-c", "command -v google-chrome || command -v chrome || command -v chromium"]).toString().trim()
let server, browser, context, page, base, problems, expected

before(async () => {
  execFileSync("crystal", ["run", "examples/bookstore/seed.cr", "--", database], { cwd: root })
  server = spawn("bin/prostore", ["web", "--port", "0"], {
    cwd: root, env: { ...process.env, DATABASE_URL: `sqlite3://${database}`, PROSTORE_ADMIN_PASSWORD: "bookstore" },
  })
  server.stderr.pipe(process.stderr)
  base = await new Promise((resolve, reject) => {
    let output = ""
    server.stdout.on("data", (data) => {
      output += data
      const address = /(http:\S+)\n/.exec(output)
      if (address) resolve(address[1])
    })
    server.on("exit", () => reject(new Error("The server did not start")))
  })
  browser = await puppeteer.launch({ executablePath: chrome, args: ["--no-sandbox", "--lang=en-US"], defaultViewport: { width: 1280, height: 860 } })
})
after(async () => {
  await browser?.close()
  server?.kill()
  rmSync(directory, { recursive: true, force: true })
})

beforeEach(async () => {
  context = await browser.createBrowserContext()
  page = await context.newPage()
  problems = []
  expected = null
  page.on("console", (message) => {
    if (["error", "warn"].includes(message.type()) && !expected?.test(message.text())) problems.push(message.text())
  })
  page.on("pageerror", (error) => problems.push(String(error)))
  page.on("request", (request) => {
    if (!request.url().startsWith(base)) problems.push(`Request to ${request.url()}`)
  })
})
afterEach(async (context_) => {
  if (!context_.passed && process.env.SHOTS) await shot(`failed ${context_.name}`)
  await context.close()
  assert.deepEqual(problems, [])
})

// ---- helpers ----

const shot = (name) => process.env.SHOTS && page.screenshot({ path: join(process.env.SHOTS, `${name.replace(/\W+/g, "-")}.png`) })
const text = (selector) => page.$eval(selector, (element) => element.innerText.replace(/\s+/g, " ").trim())
const texts = (selector) => page.$$eval(selector, (all) => all.map((element) => element.innerText.replace(/\s+/g, " ").trim()))
const until = async (check, wanted) => {
  let last
  for (const end = Date.now() + 5000; Date.now() < end; await new Promise((resolve) => setTimeout(resolve, 30))) {
    last = await check().catch((error) => error.message)
    if (typeof wanted === "function" ? wanted(last) : JSON.stringify(last) === JSON.stringify(wanted)) return last
  }
  assert.deepEqual(last, wanted)
}
const sees = (selector, wanted) => until(() => text(selector), wanted)
const heading = (wanted) => sees(".sheet h1", wanted)
const trail = () => texts(".trail li")
const click = async (name, within = "") => page.locator(`${within} ::-p-aria([name="${name}"])`.trim()).click()
const clickText = (words, within = "") => page.locator(`${within} ::-p-text(${words})`.trim()).click()
const field = (name) => `[data-column="${name}"]`
const fill = async (name, value) => {
  await page.focus(`${field(name)} :is(input, textarea)`)
  await page.keyboard.down("Control")
  await page.keyboard.press("a")
  await page.keyboard.up("Control")
  await page.keyboard.press("Backspace")
  await page.keyboard.type(value)
}
const choose = (name, option) => page.$$eval(`${field(name)} label`, (labels, option) => labels.find((label) => label.innerText.trim() === option).click(), option)
const checked = (name) => page.$$eval(`${field(name)} label:has(:checked)`, (labels) => labels.map((label) => label.innerText.trim()))
const value = (name) => page.$eval(`${field(name)} :is(input, textarea)`, (input) => input.value)
const column = async (name) => {
  const index = (await texts("th")).findIndex((title) => title.replace(/ ?[▲▼]/, "") === name)
  return texts(`tbody td:nth-child(${index + 1})`)
}

async function login(hash = "#/") {
  await page.goto(`${base}${hash}`)
  await page.waitForSelector("#password")
  await page.type("#password", "bookstore")
  await page.keyboard.press("Enter")
  await page.waitForSelector(".app")
}

// ---- tests ----

test("asks for the password and returns to the page", async () => {
  expected = /401/
  await page.goto(`${base}#/t/author/r/1`)
  await page.waitForSelector("#password")
  await shot("login")
  await page.type("#password", "wrong")
  await page.keyboard.press("Enter")
  await sees(".login .field-error", "Wrong password")
  await page.type("#password", "bookstore")
  await page.keyboard.press("Enter")
  await heading("author 1 Ada Lovelace")
  await click("Log out")
  await page.waitForSelector("#password")
  await page.reload()
  await page.waitForSelector("#password")
  assert.equal(await page.$(".app"), null)
})

test("lists the tables with their number of records", async () => {
  await login()
  await until(() => texts(".overview tbody tr"), ["author 3 3", "publisher 1 2", "book 122 14", "review 2 4"].sort())
  await shot("home")
  await page.type(".sidebar input", "revi")
  await until(() => texts(".sidebar li"), ["review"])
})

test("searches, sorts and turns pages", async () => {
  await login("#/t/book")
  await sees(".pager", "122 records ‹ 1 of 3 ›")
  await shot("table")
  await click("Next page")
  await sees(".pager", "122 records ‹ 2 of 3 ›")
  await page.keyboard.press("PageDown")
  await sees(".pager", "122 records ‹ 3 of 3 ›")

  await page.keyboard.press("/")
  await page.keyboard.type("volume 12")
  await sees(".pager", "2 records, best first")
  assert.match(page.url(), /#\/t\/book\?q=volume\+12$/)
  await page.reload()
  await sees(".pager", "2 records, best first")

  await click("title")
  await until(() => page.$eval("th[aria-sort]", (cell) => cell.ariaSort), "ascending")
  await until(() => column("title"), ["Compiler Diary, Volume 12", "Compiler Diary, Volume 120"])
  await click("title")
  await until(() => column("title"), ["Compiler Diary, Volume 120", "Compiler Diary, Volume 12"])
  assert.deepEqual(await column("tier"), ["Silver", "Silver"])
  assert.deepEqual(await column("perms"), ["Read", "Read"])

  await fillSearch("nothing like this")
  await sees(".rows .empty", "No record contains “nothing like this” as whole words. Search in any part of the text")
})

test("searches full text, best match first", async () => {
  await login("#/t/book")
  await page.waitForSelector("tbody tr")
  // Other forms of the word, and words that are not complete.
  await fillSearch("compiling program")
  await sees(".pager", (words) => /^\d+ records, best first$/.test(words))
  await shot("full-text")
  await fillSearch("ompil")
  await sees(".pager", "0 records")
  await clickText("Search in any part", ".empty")
  await sees(".pager", (words) => words.startsWith("120 records ‹"))
  assert.match(page.url(), /in=text/)
  await page.reload()
  await page.waitForSelector("tbody tr")
  assert.equal(await page.$eval(".search-in", (select) => select.value), "text")
})

test("filters by a column", async () => {
  await login("#/t/book")
  await page.waitForSelector("tbody tr")
  await page.keyboard.press("f")
  await sees("dialog h2", "Filter book")
  await page.select("#filter-column", "tier")
  await clickText("Gold", "dialog")
  await shot("filter")
  await clickText("Filter", "dialog .primary")
  await sees(".chip", "tier is Gold ×")
  await until(() => column("title"), (titles) => titles.length === 1 && titles[0].startsWith("Notes"))
  await click("Remove the filter tier is Gold")
  await clickText("Filter", ".rows-tools .quiet")
  await page.select("#filter-column", "pages")
  await clickText("Only null", "dialog")
  await until(() => column("title"), ["On Computable Numbers"])
})

test("filters by a referenced record that is chosen by its name", async () => {
  await login("#/t/book")
  await page.waitForSelector("tbody tr")
  await clickText("Filter", ".rows-tools .quiet")
  await page.select("#filter-column", "author_id")
  await shot("filter-reference")
  await clickText("Choose from author", "dialog")
  await page.waitForSelector("dialog.wide tbody tr")
  await page.type("dialog.wide .search", "alan")
  await sees("dialog.wide .pager", "1 record")
  await page.locator("dialog.wide tbody tr").click()
  await sees(".chip", "author_id is Alan Turing ×")
  await until(() => page.$("dialog"), null)
  await until(() => column("title"), ["On Computable Numbers"])
  await sees(".trail li", "book where author_id is Alan Turing")
  await page.reload()
  await sees(".chip", "author_id is Alan Turing ×")
})

test("searches with the button on a phone", async () => {
  await page.setViewport({ width: 390, height: 800, isMobile: true, hasTouch: true })
  await login("#/t/book")
  await page.waitForSelector("tbody tr")
  await page.type(".search", "volume 12")
  await page.locator(".search-box button").click()
  await sees(".pager", "2 records, best first")
  assert.equal(await page.evaluate(() => document.activeElement.matches("input")), false)
  await shot("phone-search")

  // The key of the phone searches too, it does not take the first record.
  await page.goto(`${base}#/t/book/r/2`)
  await click("Choose", field("author_id"))
  await page.waitForSelector("dialog tbody tr")
  await page.type("dialog .search", "grace")
  await page.keyboard.press("Enter")
  await sees("dialog .pager", "1 record")
  await shot("phone-choose")
  await page.locator("dialog tbody tr").click()
  await sees(`${field("author_id")} .field-reference`, "Grace Hopper in author")
})

test("downloads a list and a backup", async () => {
  const downloads = join(directory, "downloads")
  const session = await browser.target().createCDPSession()
  await session.send("Browser.setDownloadBehavior", { behavior: "allow", downloadPath: downloads, browserContextId: context.id })
  const file = (pattern) => until(async () => readdirSync(downloads).find((name) => pattern.test(name)) ?? "", (name) => pattern.test(name))

  await login("#/t/book?q=volume+12")
  await sees(".pager", "2 records, best first")
  await clickText("Export CSV", ".page-title")
  const csv = readFileSync(join(downloads, await file(/^book\.csv$/)), "utf8")
  assert.equal(csv.trim().split("\r\n").length, 3)

  await clickText("Status", ".top")
  await clickText("Create backup")
  await sees(".backup [role=status]", (words) => /^Created prostore-.*\.sqlite3, .* The download has started\.$/.test(words))
  await shot("backup")
  const copy = readFileSync(join(downloads, await file(/^prostore-.*\.sqlite3$/)))
  assert.equal(copy.subarray(0, 15).toString(), "SQLite format 3")
})

async function fillSearch(words) {
  await page.$eval(".search", (input) => input.select())
  await page.type(".search", words)
}

test("edits every kind of field", async () => {
  await login("#/t/book/r/1")
  await heading("book 1 Notes on the Analytical Engine")
  await shot("record")
  assert.deepEqual(await checked("perms"), ["Read", "Write", "Owner"])
  assert.equal(await value("cover"), "89504e47")

  await fill("title", "Notes, second edition")
  await choose("active", "no")
  await choose("status", "Archived")
  await choose("tier", "Silver")
  await choose("perms", "Write")
  await choose("perms", "Admin")
  await fill("pages", "121")
  await fill("published_at", "1844-10-01")
  await fill("price", "21.50")
  await fill("details", '{"isbn": 9007199254740993}')
  await fill("cover", "00 FF")
  await click("Set notes to null")
  await shot("record-changed")
  await clickText("Save changes", ".actions")
  await sees(".message", "Changes saved")
  await page.reload()

  await heading("book 1 Notes, second edition")
  assert.deepEqual(
    [await checked("active"), await checked("status"), await checked("tier"), await checked("perms")],
    [["no"], ["Archived"], ["Silver"], ["Read", "Admin", "Owner"]],
  )
  assert.deepEqual(
    [await value("pages"), await value("price"), await value("details"), await value("cover"), await value("notes")],
    ["121", "21.50", '{"isbn": 9007199254740993}', "00ff", ""],
  )
  assert.match(await value("published_at"), /^1844-10-01 00:00:00/)
  await clickText("Indent", field("details"))
  assert.equal(await value("details"), '{\n  "isbn": 9007199254740993\n}')
  await clickText("Discard changes", ".actions")
  await until(() => value("details"), '{"isbn": 9007199254740993}')
})

test("shows errors at the fields and saves nothing", async () => {
  expected = /422/
  await login("#/t/book/r/2")
  await heading("book 2 On Computable Numbers")
  await fill("title", "Changed")
  await fill("pages", "many")
  await fill("published_at", "tomorrow")
  await clickText("Save changes", ".actions")
  await until(() => texts(".field-error"), ["invalid integer", "invalid time — expected YYYY-MM-DD HH:MM:SS"])
  assert.equal(await page.evaluate(() => document.activeElement.id), "field-pages")
  await shot("errors")
  await clickText("Discard changes", ".actions")
  await until(() => value("title"), "On Computable Numbers")
})

test("follows references and finds the way back", async () => {
  await login("#/t/book")
  await sees(".pager", (words) => /^\d+ records/.test(words))
  await page.keyboard.press("ArrowDown")
  await page.keyboard.press("Enter")
  await heading("book 2 On Computable Numbers")
  await clickText("Alan Turing", field("author_id"))
  await heading("author 2 Alan Turing")
  await until(() => texts(".incoming li"), ["book by author_id 1 Add"])
  await clickText("book", ".incoming")
  await sees(".chip", "author_id is Alan Turing ×")
  const all = ["book", "book 2 On Computable Numbers", "author 2 Alan Turing", "book where author_id is Alan Turing"]
  await until(trail, all)
  await shot("trail")
  await page.reload()
  await until(trail, all)

  // One step with the browser, then two with the trail.
  await page.goBack()
  await heading("author 2 Alan Turing")
  await until(trail, all.slice(0, 3))
  await clickText("book", ".trail li:first-child")
  await heading("book")
  assert.deepEqual(await trail(), ["book"])
  assert.equal(await page.$eval("tr.focused td", (cell) => cell.innerText.trim()), "2")
  await page.goForward()
  await page.goForward()
  await heading("author 2 Alan Turing")
  assert.deepEqual(await trail(), all.slice(0, 3))
  await page.keyboard.press("Escape")
  await heading("book 2 On Computable Numbers")
})

test("keeps a long trail readable", async () => {
  await page.setViewport({ width: 700, height: 700 })
  await login("#/t/review/r/1")
  await heading("review 1 Ahead of its time.")
  for (let round = 0; round < 3; round++) {
    await page.locator(`${field("book_id")} .reference`).click()
    await until(() => text(".sheet h1"), (words) => words.startsWith("book 1"))
    await page.locator(".incoming .reference").click()
    await page.locator("tbody .key").click()
    await heading("review 1 Ahead of its time.")
  }
  const tabs = await page.$$eval(".trail li", (all) => all.map((tab) => tab.getBoundingClientRect()).map(({ width, right }) => ({ width, right })))
  assert.equal(tabs.length, 11)
  assert.ok(tabs.every(({ width }) => width > 60))
  assert.ok(tabs.at(-1).right <= 700)
})

test("names references in a list, and returns to the same place in it", async () => {
  await login("#/t/book?page=2")
  await page.waitForSelector("tbody tr")
  assert.equal((await column("author_id"))[5], "3 Grace Hopper")
  const row = "tbody tr:nth-child(45)"
  await page.$eval(row, (element) => element.scrollIntoView())
  const top = () => page.$eval(".rows", (rows) => rows.scrollTop)
  const before = await top()
  assert.ok(before > 500)
  // The names of the columns stay in view.
  assert.ok(await page.$eval("th", (cell) => cell.getBoundingClientRect().top > 100))
  await page.$eval(`${row} .key`, (link) => link.click())
  await page.waitForSelector(".record")
  await page.goBack()
  await page.waitForSelector(row)
  await until(top, before)
})

test("starts the trail of a shared link with the table", async () => {
  await login("#/t/review/r/1")
  await heading("review 1 Ahead of its time.")
  assert.deepEqual(await trail(), ["review", "review 1 Ahead of its time."])
  await clickText("review", ".trail li:first-child")
  await heading("review")
  await until(() => column("body"), ["Ahead of its time.", "Too few pictures, but <b>brilliant</b>."])
})

test("chooses a reference without losing other changes", async () => {
  await login("#/t/book/r/2")
  await heading("book 2 On Computable Numbers")
  await fill("pages", "36")
  await click("Choose", field("author_id"))
  await page.waitForSelector("dialog tbody tr")
  await shot("choose")
  await page.type("dialog .search", "grace")
  // Without waiting for the result
  await page.keyboard.press("Enter")
  await sees(`${field("author_id")} .field-reference`, "Grace Hopper in author")
  assert.equal(await value("pages"), "36")
  await clickText("Save changes", ".actions")
  await sees(".message", "Changes saved")
  await page.reload()
  await sees(`${field("author_id")} .field-reference`, "Grace Hopper in author")
})

test("asks before unsaved changes are lost", async () => {
  await login("#/t/author")
  await page.waitForSelector("tbody tr")
  await click("2")
  await heading("author 2 Alan Turing")
  await fill("bio", "draft")
  await page.keyboard.press("Escape")
  for (const leave of [() => page.goBack(), () => page.keyboard.press("Escape"), () => clickText("publisher", ".sidebar")]) {
    await leave().catch(() => {})
    await sees("dialog h2", "Leave without saving?")
    await clickText("Keep editing", "dialog")
    await until(() => page.$("dialog"), null)
    assert.equal(await value("bio"), "draft")
    assert.match(page.url(), /#\/t\/author\/r\/2$/)
  }
  await shot("unsaved")
  await page.evaluate(() => history.back())
  await sees("dialog h2", "Leave without saving?")
  await clickText("Leave", "dialog .buttons .danger")
  await heading("author")
  await until(() => column("bio").then((bios) => bios[1]), "null")
})

test("creates and deletes a record from the other side of a reference", async () => {
  await login("#/t/author/r/1")
  await heading("author 1 Ada Lovelace")
  await clickText("Add", ".incoming")
  await heading("New book")
  assert.equal(await value("author_id"), "1")
  await sees(`${field("author_id")} .field-reference`, "Ada Lovelace in author")
  await clickText("Create record", ".actions")
  await until(() => texts(".field-error"), ["required", "required", "required", "required"])
  await shot("new")
  await fill("title", "<script>alert(1)</script>")
  await choose("active", "yes")
  await choose("status", "Draft")
  await choose("tier", "Gold")
  await choose("perms", "Read")
  await clickText("Create record", ".actions")
  await heading("book 123 <script>alert(1)</script>")
  assert.deepEqual((await trail()).slice(-2), ["author 1 Ada Lovelace", "book 123 <script>alert(1)</script>"])

  await clickText("Delete", ".actions")
  await sees("dialog h2", "Delete book 123?")
  await clickText("Delete", "dialog .buttons .danger")
  await heading("author 1 Ada Lovelace")
  await until(() => texts(".incoming li"), ["book by author_id 1 Add"])
  expected = /404/
  await page.goto(`${base}#/t/book/r/123`)
  await until(() => text(".sheet .empty"), (words) => words.startsWith("There is no such record"))
})

test("deletes several records at once", async () => {
  await login("#/t/book?sort=id&dir=desc")
  await sees(".pager", "122 records ‹ 1 of 3 ›")
  await clickText("Select", ".rows-tools .quiet")
  await sees(".actions [role=status]", "Select the records to delete")
  await page.click("tbody tr:nth-child(1)")
  await page.keyboard.down("Shift")
  await page.click("tbody tr:nth-child(3) .select input")
  await page.keyboard.up("Shift")
  await sees(".actions [role=status]", "3 selected")
  await page.click("tbody tr:nth-child(2) .select input")
  await sees(".actions [role=status]", "2 selected")
  assert.equal(await page.$eval("th.select input", (box) => box.indeterminate), true)
  // The selection survives turning the page.
  await click("Next page")
  await sees(".pager", "122 records ‹ 2 of 3 ›")
  await until(() => page.$eval("tbody tr .key, tbody tr td:nth-child(2)", (cell) => cell.innerText.trim()), "72")
  await page.keyboard.press("x")
  await sees(".actions [role=status]", "3 selected")
  await shot("selected")
  await clickText("Delete 3 records", ".actions")
  await sees("dialog p", "“Compiler Diary, Volume 120”, “Compiler Diary, Volume 118”, and “Compiler Diary, Volume 70” will be deleted. This cannot be undone.")
  await shot("delete-several")
  await clickText("Delete 3 records", "dialog .danger")
  await sees(".message", "Deleted 3 records")
  await sees(".pager", "119 records ‹ 2 of 3 ›")
  assert.equal(await page.$(".actions"), null)

  // All of the page, and Escape to stop.
  await clickText("Select", ".rows-tools .quiet")
  await page.click("th.select input")
  await sees(".actions [role=status]", "50 selected")
  await page.click("th.select input")
  await sees(".actions [role=status]", "Select the records to delete")
  await page.keyboard.press("Escape")
  await until(() => page.$(".actions"), null)
})

test("deletes none if one is still referenced", async () => {
  expected = /422/
  await login("#/t/author")
  await page.waitForSelector("tbody tr")
  const names = await column("name")
  await clickText("Select", ".rows-tools .quiet")
  await page.click("th.select input")
  await clickText("Delete 3 records", ".actions")
  await clickText("Delete 3 records", "dialog .danger")
  await sees("dialog h2", "Nothing was deleted")
  await sees("dialog p", (words) => words.endsWith("Other records still reference at least one of them."))
  await shot("delete-refused")
  await clickText("Close", "dialog")
  await sees(".actions [role=status]", "3 selected")
  assert.equal(names.length, 3)
  await until(() => page.$$eval("tbody tr", (all) => all.length), 3)
})

test("works with the keyboard", async () => {
  await login("#/t/author")
  await page.waitForSelector("tbody tr")
  await page.keyboard.press("?")
  await sees("dialog h2", "Keys")
  await page.keyboard.press("Escape")
  await until(() => page.$("dialog"), null)
  await page.keyboard.press("h")
  await until(() => page.$eval(".sidebar", (element) => element.checkVisibility()), false)
  await page.keyboard.press("n")
  await heading("New author")
  await page.keyboard.press("e")
  await page.keyboard.press("Tab")
  await fill("name", "Edsger")
  await page.keyboard.down("Control")
  await page.keyboard.press("s")
  await page.keyboard.up("Control")
  await heading("author 4 Edsger")
  await page.keyboard.press("Escape")
  await heading("author")
  await until(() => column("id"), ["1", "2", "3", "4"])
  await page.keyboard.press("ArrowDown")
  await page.keyboard.press("ArrowDown")
  await page.keyboard.press("ArrowDown")
  await page.keyboard.press("d")
  await sees("dialog h2", "Delete author 4?")
  await clickText("Delete", "dialog .buttons .danger")
  await until(() => column("name"), ["Ada Lovelace", "Alan Turing", "Grace Hopper"])
})

test("shows prostore's own tables without changing them", async () => {
  await login("#/t/prostore_schema")
  await page.waitForSelector("tbody tr")
  assert.equal(await page.$(".page-title .button"), null)
  await page.keyboard.press("Enter")
  await until(() => text(".sheet h1"), (words) => words.startsWith("prostore_schema author"))
  assert.equal(await page.$(".actions"), null)
  assert.equal(await page.$(".field :is(input, textarea):not(:disabled)"), null)
  await clickText("Status", ".top")
  await heading("Status")
  await until(() => texts("section p"), (words) => words[0] === "The database is as prostore left it.")
  await shot("status")
})

test("keeps unsaved changes when the session ends", async () => {
  expected = /401/
  await login("#/t/author/r/3")
  await heading("author 3 Grace Hopper")
  await fill("bio", "Found the bug.")
  await page.evaluate(() => fetch("api/logout", { method: "POST", headers: { "X-Prostore-Admin": "1" } }))
  await clickText("Save changes", ".actions")
  await page.waitForSelector("#password")
  await page.type("#password", "bookstore")
  await page.keyboard.press("Enter")
  await until(() => value("bio"), "Found the bug.")
  await clickText("Save changes", ".actions")
  await sees(".message", "Changes saved")
})

test("fits on a phone, also in the dark", async () => {
  await page.setViewport({ width: 390, height: 800, isMobile: true, hasTouch: true })
  await login("#/t/book/r/3")
  await heading("book 3 Compiler Diary, Volume 1")
  const overflow = () => page.evaluate(() => document.documentElement.scrollWidth - innerWidth)
  assert.equal(await overflow(), 0)
  await shot("phone-record")
  await page.emulateMediaFeatures([{ name: "prefers-color-scheme", value: "dark" }])
  await shot("phone-record-dark")
  await page.goto(`${base}#/t/book`)
  await page.waitForSelector("tbody tr")
  assert.equal(await overflow(), 0)
  await shot("phone-table-dark")
  await clickText("Select", ".rows-tools .quiet")
  await page.locator("tbody tr:nth-child(2)").click()
  await sees(".actions [role=status]", "1 selected")
  assert.equal(await overflow(), 0)
  await shot("phone-selected-dark")
  await page.setViewport({ width: 1280, height: 860 })
  await shot("table-dark")
  await page.goto(`${base}#/t/book/r/1`)
  await page.waitForSelector(".record")
  await shot("record-dark")
})
