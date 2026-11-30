// Copies a JSON settings file with secrets removed.
// Works with macOS JavaScript for Automation (osascript -l JavaScript) and with node.
// Usage: sanitize.js <in.json> <out.json>
var SECRET_KEY = /(token|secret|password|passwd|api_?key|credential|cookie|oauth|session_?key|private_?key|^env$|^headers$|mcpServers)/i;
var SECRET_VALUE = /(sk-ant-[A-Za-z0-9_\-]{10,}|\b(ghp|gho|ghu|ghs|github_pat)_[A-Za-z0-9_]{20,}|\bxox[abposr]-[A-Za-z0-9\-]{10,}|\bAKIA[0-9A-Z]{16}\b|Bearer\s+[A-Za-z0-9._\-]{20,})/g;

function clean(v) {
  if (Array.isArray(v)) return v.map(clean);
  if (v && typeof v === 'object') {
    var out = {};
    for (var k in v) {
      if (!Object.prototype.hasOwnProperty.call(v, k)) continue;
      var x = v[k];
      // Numbers and true/false are never secrets (keeps token usage counters).
      if (SECRET_KEY.test(k) && (typeof x === 'string' || (x && typeof x === 'object'))) {
        out[k] = '[REMOVED]';
        continue;
      }
      out[k] = clean(x);
    }
    return out;
  }
  if (typeof v === 'string') return v.replace(SECRET_VALUE, '[REDACTED]');
  return v;
}

function transform(text) { return JSON.stringify(clean(JSON.parse(text)), null, 2); }

// osascript -l JavaScript calls run(argv).
function run(argv) {
  ObjC.import('Foundation');
  var s = $.NSString.stringWithContentsOfFileEncodingError(argv[0], $.NSUTF8StringEncoding, null);
  if (s.isNil()) throw new Error('cannot read ' + argv[0]);
  var ok = $(transform(s.js)).writeToFileAtomicallyEncodingError(argv[1], true, $.NSUTF8StringEncoding, null);
  if (!ok) throw new Error('cannot write ' + argv[1]);
}

// node
if (typeof ObjC === 'undefined' && typeof require !== 'undefined') {
  var fs = require('fs');
  fs.writeFileSync(process.argv[3], transform(fs.readFileSync(process.argv[2], 'utf8')));
}
