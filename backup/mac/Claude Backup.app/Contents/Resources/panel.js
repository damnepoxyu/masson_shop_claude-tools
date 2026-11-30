// Claude Backup window for macOS.
// Built-in macOS JavaScript (JXA) + Cocoa, nothing to install.
// Run: osascript -l JavaScript panel.js <Resources folder>
ObjC.import('Foundation');
// Early log (no shell needed), so a hang at start shows up in app.log.
function early(m) {
  try {
    var dir = $.NSHomeDirectory().js + '/Library/Application Support/ClaudeBackup';
    var path = dir + '/app.log';
    var fm = $.NSFileManager.defaultManager;
    fm.createDirectoryAtPathWithIntermediateDirectoriesAttributesError(dir, true, $(), null);
    if (!fm.fileExistsAtPath(path)) fm.createFileAtPathContentsAttributes(path, $.NSData.data, $());
    var h = $.NSFileHandle.fileHandleForWritingAtPath(path);
    h.seekToEndOfFile;
    h.writeData($(new Date().toISOString() + ' panel: ' + m + '\n').dataUsingEncoding($.NSUTF8StringEncoding));
    h.closeFile;
  } catch (e) {}
}
early('script loaded');
ObjC.import('Cocoa');
early('Cocoa imported');

var RES = '';
var SCRIPT = '';
var STATE_DIR = '';
var CHATS_URL = 'https://claude.ai/settings/data-privacy-controls';

var shellApp = Application.currentApplication();
shellApp.includeStandardAdditions = true;
early('standard additions ready');

// AppKit constants, with their numeric values in case the bridge does not know a name.
function K(name, fallback) { var v; try { v = $[name]; } catch (e) { v = undefined; } return (v === undefined || v === null || (typeof v === 'object' && typeof fallback !== 'string')) ? fallback : v; }
var C = {
  BoxCustom: K('NSBoxCustom', 4), BoxSeparator: K('NSBoxSeparator', 2), NoTitle: K('NSNoTitle', 0),
  Truncate: K('NSLineBreakByTruncatingTail', 4), Wrap: K('NSLineBreakByWordWrapping', 0),
  AlignRight: K('NSTextAlignmentRight', 1), BezelRounded: K('NSBezelStyleRounded', 1),
  SizeLarge: K('NSControlSizeLarge', 3), ImageLeft: K('NSImageLeft', 2), ButtonSwitch: K('NSButtonTypeSwitch', 3),
  Titled: K('NSWindowStyleMaskTitled', 1), Closable: K('NSWindowStyleMaskClosable', 2),
  Mini: K('NSWindowStyleMaskMiniaturizable', 4), Buffered: K('NSBackingStoreBuffered', 2),
  Regular: K('NSApplicationActivationPolicyRegular', 0)
};

function q(s) { return "'" + String(s).replace(/'/g, "'\\''") + "'"; }
function sh(cmd) {
  try { return shellApp.doShellScript(cmd, { alteringLineEndings: false }); } catch (e) { return ''; }
}
function script(arg) { return sh('/bin/bash ' + q(SCRIPT) + ' ' + arg); }
function writeState(name, value) {
  sh('mkdir -p ' + q(STATE_DIR) + ' && printf %s ' + q(value) + ' > ' + q(STATE_DIR + '/' + name));
}

function readStatus() {
  var st = {};
  script('--status').split('\n').forEach(function (line) {
    var i = line.indexOf('=');
    if (i > 0) st[line.slice(0, i)] = line.slice(i + 1);
  });
  return st;
}

// ---------- small UI helpers ----------
var W = 480, H = 596;
function R(x, top, w, h) { return $.NSMakeRect(x, H - top - h, w, h); }
function rgb(r, g, b) { return $.NSColor.colorWithSRGBRedGreenBlueAlpha(r / 255, g / 255, b / 255, 1); }
var ORANGE = rgb(201, 100, 66), GREEN = rgb(52, 199, 89), AMBER = rgb(255, 159, 10);

var content; // window content view
function add(v) { content.addSubview(v); return v; }

function label(text, x, top, w, h, size, opts) {
  opts = opts || {};
  var t = $.NSTextField.labelWithString(text);
  t.frame = R(x, top, w, h);
  t.font = opts.bold ? $.NSFont.boldSystemFontOfSize(size) : (opts.medium ? $.NSFont.systemFontOfSizeWeight(size, 0.23) : $.NSFont.systemFontOfSize(size));
  if (opts.gray) t.textColor = $.NSColor.secondaryLabelColor;
  if (opts.color) t.textColor = opts.color;
  t.lineBreakMode = C.Truncate;
  if (opts.wrap) { t.lineBreakMode = C.Wrap; t.maximumNumberOfLines = 3; }
  return add(t);
}

// SF Symbol image. Never pass JS null to an NSString parameter: it becomes NSNull and crashes.
function sfSymbol(name) { return $.NSImage.imageWithSystemSymbolNameAccessibilityDescription(name, name); }

function symbol(name, x, top, size, color) {
  var img = sfSymbol(name);
  var v = $.NSImageView.alloc.initWithFrame(R(x, top, size, size));
  if (img && !img.isNil()) {
    var cfg = $.NSImageSymbolConfiguration.configurationWithPointSizeWeight(size * 0.8, 0.23);
    v.image = img.imageWithSymbolConfiguration(cfg);
  }
  v.contentTintColor = color || ORANGE;
  return add(v);
}

function card(top, h) {
  var b = $.NSBox.alloc.initWithFrame(R(18, top, W - 36, h));
  b.boxType = C.BoxCustom;
  b.fillColor = $.NSColor.controlBackgroundColor;
  b.borderColor = $.NSColor.separatorColor;
  b.borderWidth = 0.5;
  b.cornerRadius = 10;
  b.titlePosition = C.NoTitle;
  return add(b);
}

function separator(top) {
  var b = $.NSBox.alloc.initWithFrame(R(30, top, W - 60, 1));
  b.boxType = C.BoxSeparator;
  return add(b);
}

function button(title, tag, x, top, w, h, opts) {
  opts = opts || {};
  var b = $.NSButton.buttonWithTitleTargetAction(title, handler, 'act:');
  b.tag = tag;
  b.frame = R(x, top, w, h);
  if (opts.link) {
    b.bordered = false;
    b.contentTintColor = $.NSColor.linkColor;
    b.alignment = C.AlignRight;
  } else {
    b.bezelStyle = C.BezelRounded;
  }
  if (opts.large) b.controlSize = C.SizeLarge;
  if (opts.symbol) {
    var img = sfSymbol(opts.symbol);
    if (img && !img.isNil()) { b.image = img; b.imagePosition = C.ImageLeft; }
  }
  return add(b);
}

// One row inside a card: icon, gray label, value, optional link on the right.
function row(top, sym, name, link, tag) {
  symbol(sym, 34, top + 10, 20);
  label(name, 64, top + 11, 124, 18, 13, { gray: true });
  var value = label('', 190, top + 11, link ? 186 : 262, 18, 13, { medium: true });
  if (link) button(link, tag, 360, top + 8, 92, 24, { link: true });
  return value;
}

// ---------- dialogs ----------
function alert(text, info, buttons) {
  var a = $.NSAlert.alloc.init;
  a.messageText = text;
  a.informativeText = info || '';
  (buttons || ['OK']).forEach(function (b) { a.addButtonWithTitle(b); });
  $.NSApp.activateIgnoringOtherApps(true);
  return a.runModal - 1000; // 0 = first button
}

function askText(text, info, value) {
  var a = $.NSAlert.alloc.init;
  a.messageText = text;
  a.informativeText = info || '';
  a.addButtonWithTitle('Сохранить');
  a.addButtonWithTitle('Отмена');
  var tf = $.NSTextField.alloc.initWithFrame($.NSMakeRect(0, 0, 260, 24));
  tf.stringValue = value || '';
  a.accessoryView = tf;
  a.window.initialFirstResponder = tf;
  $.NSApp.activateIgnoringOtherApps(true);
  if (a.runModal !== 1000) return null;
  return tf.stringValue.js.trim();
}

// ---------- state shown in the window ----------
var ui = {};
var st = {};
var backupTask = null;
var ticks = 0;

function sizeRu(s) {
  return (s || '').replace(/([0-9.,]+)K$/, '$1 КБ').replace(/([0-9.,]+)M$/, '$1 МБ').replace(/([0-9.,]+)G$/, '$1 ГБ').replace(/([0-9.,]+)B$/, '$1 Б');
}
function two(n) { return (n < 10 ? '0' : '') + n; }
function dayText(epoch) {
  var d = new Date(epoch * 1000), now = new Date();
  var t = two(d.getHours()) + ':' + two(d.getMinutes());
  var start = new Date(now.getFullYear(), now.getMonth(), now.getDate()).getTime();
  if (d.getTime() >= start) return 'Сегодня в ' + t;
  if (d.getTime() >= start - 86400000) return 'Вчера в ' + t;
  return two(d.getDate()) + '.' + two(d.getMonth() + 1) + '.' + d.getFullYear() + ' в ' + t;
}

function refresh() {
  st = readStatus();
  var paused = st.paused === '1';
  var running = st.running === '1' || backupTask !== null;
  ui.statusIcon.image = sfSymbol(paused ? 'pause.circle.fill' : 'checkmark.circle.fill');
  ui.statusIcon.contentTintColor = paused ? AMBER : GREEN;
  ui.title.stringValue = paused ? 'Автобэкап на паузе' : 'Автобэкап включён';
  ui.subtitle.stringValue = running ? 'Сейчас делается бэкап…'
    : paused ? 'Бэкапы сами не делаются. Включите переключатель «Автобэкап».'
    : st.today_done === '1' ? 'Сегодняшний бэкап уже сделан'
    : 'Сегодняшний бэкап ещё впереди';

  var lastEpoch = parseInt(st.last_epoch || '0', 10);
  ui.last.stringValue = lastEpoch > 0 ? dayText(lastEpoch) + ' · ' + sizeRu(st.last_size) : 'Ещё не было';
  ui.next.stringValue = paused ? 'Не будет, пока на паузе' : (st.next || '');
  ui.window.stringValue = 'Каждый день ' + (st.window || '18:00-22:00').replace('-', '–');
  var dest = st.dest || '';
  ui.folder.stringValue = dest.split('/').pop() || dest;
  ui.folder.toolTip = dest;
  ui.name.stringValue = st.name || '';
  ui.toggle.state = paused ? 0 : 1;

  var picked = parseInt(st.chats_picked || '0', 10);
  ui.chats.stringValue = picked > 0 ? 'В архиве с ' + dayText(picked).replace('Сегодня в', 'сегодня,').replace('Вчера в', 'вчера,') : 'Ещё не выгружались';
  tickTimer();
}

function tickTimer() {
  var due = parseInt(st.chats_due || '0', 10);
  var left = due - Math.floor(Date.now() / 1000);
  if (due <= 0) { ui.timer.stringValue = ''; return; }
  if (left <= 0) {
    ui.timer.stringValue = 'Пора выгрузить чаты';
    ui.timer.textColor = ORANGE;
    return;
  }
  var d = Math.floor(left / 86400), h = Math.floor(left % 86400 / 3600), m = Math.floor(left % 3600 / 60), s = left % 60;
  ui.timer.stringValue = 'Напоминание через ' + (d > 0 ? d + ' д ' : '') + two(h) + ':' + two(m) + ':' + two(s);
  ui.timer.textColor = $.NSColor.secondaryLabelColor;
}

// ---------- actions ----------
var T_SHOW = 1, T_WINDOW = 2, T_FOLDER = 3, T_NAME = 4, T_TOGGLE = 5, T_CHATS = 6, T_NOW = 7, T_OPEN = 8;

function act(tag) {
  if (tag === T_SHOW) {
    if (st.last_file) sh('open -R ' + q(st.last_file));
    else alert('Бэкапов пока нет', 'Нажмите «Сделать бэкап сейчас», чтобы сделать первый.');
  } else if (tag === T_WINDOW) {
    var w = askText('Время бэкапа', 'В какой промежуток делать бэкап? Например: 18:00-22:00\n\nБэкап сделается один раз в случайное время внутри промежутка. Если компьютер был выключен всё это время, бэкап сделается сразу при включении.', st.window || '18:00-22:00');
    if (w === null) return;
    w = w.replace(/\s/g, '').replace(/[–—]/g, '-').replace(/\./g, ':');
    var m = w.match(/^(\d{1,2}):(\d{2})-(\d{1,2}):(\d{2})$/);
    if (!m || +m[1] > 23 || +m[3] > 23 || +m[2] > 59 || +m[4] > 59 || (+m[3] * 60 + +m[4]) <= (+m[1] * 60 + +m[2])) {
      alert('Не понял время', 'Напишите так: 18:00-22:00. Время «до» должно быть позже времени «с».');
      return;
    }
    writeState('window', two(+m[1]) + ':' + m[2] + '-' + two(+m[3]) + ':' + m[4]);
  } else if (tag === T_FOLDER) {
    var p = $.NSOpenPanel.openPanel;
    p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true;
    p.prompt = 'Выбрать'; p.message = 'Куда сохранять бэкапы Claude';
    $.NSApp.activateIgnoringOtherApps(true);
    if (p.runModal !== 1) return;
    var path = p.URL.path.js;
    var home = $.NSHomeDirectory().js;
    if (/^\/Volumes\//.test(path) || ['/Desktop', '/Documents', '/Downloads', '/Library/Mobile Documents'].some(function (d) { return path.indexOf(home + d) === 0; })) {
      if (alert('Эта папка защищена macOS', 'Фоновый бэкап может не суметь туда записать, и тогда сохранит файл в папку ClaudeBackups в вашей домашней папке. Надёжнее выбрать обычную папку в домашней папке.', ['Выбрать другую', 'Всё равно использовать']) !== 1) return;
    }
    writeState('dest', path);
  } else if (tag === T_NAME) {
    var n = askText('Чей бэкап', 'Это имя пишется в названии файла бэкапа.', st.name || '');
    if (n) writeState('name', n);
  } else if (tag === T_TOGGLE) {
    if (ui.toggle.state === 1) sh('rm -f ' + q(STATE_DIR + '/paused'));
    else writeState('paused', '1');
  } else if (tag === T_CHATS) {
    script('--chats-requested');
    sh('open ' + q(CHATS_URL));
    alert('Выгрузка обычных чатов', 'В браузере откроются настройки claude.ai.\n\n1. Нажмите «Export data» (Экспорт данных).\n2. Через некоторое время придёт письмо со ссылкой. Скачайте по ней файл.\n3. Больше ничего делать не нужно: Claude Backup сам найдёт файл в «Загрузках» и положит его в архив.\n\nЕсли macOS спросит, можно ли Claude Backup открыть папку «Загрузки», нажмите «Разрешить».');
  } else if (tag === T_NOW) {
    if (backupTask) return;
    var t = $.NSTask.alloc.init;
    t.launchPath = '/bin/bash';
    t.arguments = $([SCRIPT, '--now']);
    t.standardOutput = $.NSPipe.pipe;
    t.launch;
    backupTask = t;
    ui.now.enabled = false;
    ui.now.title = 'Делаю бэкап…';
  } else if (tag === T_OPEN) {
    sh('mkdir -p ' + q(st.dest) + ' && open ' + q(st.dest));
  }
  refresh();
}

function backupFinished() {
  var ok = backupTask.terminationStatus === 0;
  backupTask = null;
  ui.now.enabled = true;
  ui.now.title = 'Сделать бэкап сейчас';
  refresh();
  if (ok) {
    if (alert('Бэкап готов', (st.last_file || '').split('/').pop(), ['Показать файл', 'OK']) === 0) sh('open -R ' + q(st.last_file));
  } else {
    alert('Не получилось сделать бэкап', 'Подробности в файле:\n' + STATE_DIR + '/backup.log\n\nОтправьте этот файл тому, кто помогает с настройкой.');
  }
}

function tick() {
  ticks++;
  if (backupTask && !backupTask.isRunning) backupFinished();
  if (ticks % 30 === 0) {
    if (parseInt(st.chats_requested || '0', 10) > 0) script('--pick-export');
    refresh();
  } else {
    tickTimer();
  }
}

ObjC.registerSubclass({
  name: 'CBHandler',
  superclass: 'NSObject',
  protocols: ['NSWindowDelegate'],
  methods: {
    'act:': { types: ['void', ['id']], implementation: function (sender) { act(sender.tag); } },
    'tick:': { types: ['void', ['id']], implementation: function (timer) { tick(); } },
    'windowWillClose:': { types: ['void', ['id']], implementation: function (n) { $.NSApp.terminate($()); } }
  }
});
var handler = $.CBHandler.alloc.init;
early('handler class registered');

function buildWindow() {
  var win = $.NSWindow.alloc.initWithContentRectStyleMaskBackingDefer(
    $.NSMakeRect(0, 0, W, H),
    C.Titled | C.Closable | C.Mini,
    C.Buffered, false);
  win.title = 'Бэкап Claude';
  win.releasedWhenClosed = false;
  win.delegate = handler;
  content = win.contentView;

  // Header
  var icon = $.NSImageView.alloc.initWithFrame(R(22, 14, 64, 64));
  icon.image = $.NSImage.alloc.initWithContentsOfFile(RES + '/AppIcon.icns');
  add(icon);
  ui.statusIcon = symbol('checkmark.circle.fill', 100, 22, 24, GREEN);
  ui.title = label('', 130, 20, 330, 28, 19, { bold: true });
  ui.subtitle = label('', 100, 52, 360, 20, 13, { gray: true });

  // Card 1: last / next
  card(92, 80);
  ui.last = row(92, 'archivebox', 'Последний бэкап', 'Показать', T_SHOW);
  separator(132);
  ui.next = row(132, 'arrow.right', 'Следующий');

  // Card 2: settings
  card(184, 160);
  ui.window = row(184, 'clock', 'Время бэкапа', 'Изменить', T_WINDOW);
  separator(224);
  ui.folder = row(224, 'folder', 'Папка', 'Изменить', T_FOLDER);
  separator(264);
  ui.name = row(264, 'person', 'Чей бэкап', 'Изменить', T_NAME);
  separator(304);
  symbol('power', 34, 314, 20);
  label('Автобэкап', 64, 315, 124, 18, 13, { gray: true });
  label('Делать бэкап сам каждый день', 190, 315, 200, 18, 13, { medium: true });
  var sw;
  try { sw = $.NSSwitch.alloc.initWithFrame(R(406, 310, 42, 26)); } catch (e) { sw = null; }
  if (!sw || sw.isNil()) {
    sw = $.NSButton.alloc.initWithFrame(R(420, 312, 24, 22));
    sw.buttonType = C.ButtonSwitch;
    sw.title = '';
  }
  sw.target = handler; sw.action = 'act:'; sw.tag = T_TOGGLE;
  ui.toggle = add(sw);

  // Card 3: claude.ai chats
  card(356, 112);
  ui.chats = row(356, 'bubble.left.and.bubble.right', 'Обычные чаты');
  separator(396);
  symbol('timer', 34, 408, 20, $.NSColor.secondaryLabelColor);
  ui.timer = label('', 64, 409, 200, 18, 13, { gray: true });
  button('Выгрузить обычные чаты', T_CHATS, 262, 403, 196, 30, { symbol: 'square.and.arrow.down' });
  label('Чаты с сайта claude.ai хранятся в облаке Anthropic и в автобэкап сами не попадают. Их нужно выгружать вручную, приложение напомнит раз в 2 дня.', 34, 436, W - 68, 30, 11, { gray: true, wrap: true });

  // Main buttons
  ui.now = button('Сделать бэкап сейчас', T_NOW, 14, 482, W - 28, 44, { large: true, symbol: 'arrow.down.circle.fill' });
  ui.now.bezelColor = ORANGE;
  ui.now.keyEquivalent = '\r';
  ui.now.font = $.NSFont.boldSystemFontOfSize(15);
  button('Открыть папку с бэкапами', T_OPEN, 14, 534, W - 28, 36, { symbol: 'folder' });

  win.center;
  return win;
}

function buildMenu() {
  var bar = $.NSMenu.alloc.init;
  var appItem = $.NSMenuItem.alloc.init;
  bar.addItem(appItem);
  var appMenu = $.NSMenu.alloc.init;
  appMenu.addItem($.NSMenuItem.alloc.initWithTitleActionKeyEquivalent('Закрыть Claude Backup', 'terminate:', 'q'));
  appItem.submenu = appMenu;
  var editItem = $.NSMenuItem.alloc.init;
  bar.addItem(editItem);
  var edit = $.NSMenu.alloc.initWithTitle('Правка');
  edit.addItem($.NSMenuItem.alloc.initWithTitleActionKeyEquivalent('Вырезать', 'cut:', 'x'));
  edit.addItem($.NSMenuItem.alloc.initWithTitleActionKeyEquivalent('Копировать', 'copy:', 'c'));
  edit.addItem($.NSMenuItem.alloc.initWithTitleActionKeyEquivalent('Вставить', 'paste:', 'v'));
  edit.addItem($.NSMenuItem.alloc.initWithTitleActionKeyEquivalent('Выбрать всё', 'selectAll:', 'a'));
  editItem.submenu = edit;
  $.NSApp.mainMenu = bar;
}

function logLine(m) {
  sh('mkdir -p ' + q(STATE_DIR) + ' && printf "%s panel: %s\\n" "$(date "+%Y-%m-%d %H:%M:%S")" ' + q(m) + ' >> ' + q(STATE_DIR + '/app.log'));
}

// First start from the download: offer to install into Applications.
function installFlow(appPath) {
  if (alert('Установить Claude Backup в «Программы»?', 'Раз в день, вечером, приложение будет само сохранять полный бэкап Claude в папку ClaudeBackups. После установки скачанный файл можно удалить.', ['Установить', 'Отмена']) !== 0) return;
  var out = sh(q(appPath + '/Contents/MacOS/ClaudeBackup') + ' --do-install 2>&1');
  logLine('install: ' + out);
  if (out.indexOf('ok:') !== 0) {
    alert('Не получилось установить', 'Перетащите «Claude Backup» в папку «Программы» вручную и откройте его оттуда.\n\n' + out);
  }
}

function run(argv) {
  try { return main(argv); } catch (e) {
    early('ERROR ' + e);
    try { alert('Claude Backup не смог открыть окно', String(e) + '\n\nПришлите файл app.log из папки ~/Library/Application Support/ClaudeBackup тому, кто помогает с настройкой.'); } catch (e2) {}
    throw e;
  }
}

function main(argv) {
  RES = argv[0];
  SCRIPT = RES + '/claude-backup.sh';
  STATE_DIR = $.NSHomeDirectory().js + '/Library/Application Support/ClaudeBackup';
  early('run() called');
  logLine('start ' + (argv[1] || ''));

  var app = $.NSApplication.sharedApplication;
  app.setActivationPolicy(C.Regular);
  var appIcon = $.NSImage.alloc.initWithContentsOfFile(RES + '/AppIcon.icns');
  if (appIcon && !appIcon.isNil()) app.applicationIconImage = appIcon;
  buildMenu();
  early('menu built');
  app.finishLaunching;
  early('finishLaunching done');
  app.activateIgnoringOtherApps(true);

  if (argv[1] === '--install-from') { installFlow(argv[2]); return 'install'; }

  // Very first start: whose backups are these (the name goes into the file name).
  var nameNow = sh('cat ' + q(STATE_DIR + '/name') + ' 2>/dev/null');
  if (!nameNow) {
    var guess = sh('/bin/bash ' + q(SCRIPT) + ' --status | sed -n "s/^name=//p"');
    var n = askText('Как вас подписывать в названии файла бэкапа?', 'Это имя будет в названии каждого файла бэкапа.', guess);
    writeState('name', n || guess || 'user');
  }

  var win = buildWindow();
  refresh();
  // Self-test: CB_SNAPSHOT=/path/out.png renders the window into a picture and quits.
  var snap = $.NSProcessInfo.processInfo.environment.objectForKey('CB_SNAPSHOT');
  if (snap && !snap.isNil()) {
    var view = win.contentView;
    var rep = view.bitmapImageRepForCachingDisplayInRect(view.bounds);
    view.cacheDisplayInRectToBitmapImageRep(view.bounds, rep);
    rep.representationUsingTypeProperties($.NSBitmapImageFileTypePNG === undefined ? 4 : $.NSBitmapImageFileTypePNG, $({})).writeToFileAtomically(snap.js, true);
    return 'snapshot written';
  }
  win.makeKeyAndOrderFront($());
  app.activateIgnoringOtherApps(true);
  logLine('window shown');

  // Event loop (osascript has no app.run loop of its own).
  var mask = K('NSEventMaskAny', 4294967295);
  var mode = K('NSDefaultRunLoopMode', 'kCFRunLoopDefaultMode');
  var lastTick = Date.now();
  while (true) {
    var ev = app.nextEventMatchingMaskUntilDateInModeDequeue(mask, $.NSDate.dateWithTimeIntervalSinceNow(0.2), mode, true);
    if (ev && !ev.isNil()) app.sendEvent(ev);
    app.updateWindows;
    if (Date.now() - lastTick >= 1000) { lastTick = Date.now(); tick(); }
    if (!win.isVisible && !win.isMiniaturized) break;
  }
  return 'closed';
}
