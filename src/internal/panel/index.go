// 面板静态资源与安全响应头。go:embed 打进二进制，无外部构建。
package panel

import (
	"crypto/sha256"
	_ "embed"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"strings"
)

//go:embed index.html
var indexHTMLRaw []byte

//go:embed theme.js
var themeJS []byte

//go:embed app.js
var appJS []byte

// fingerprint 内容指纹（sha256 前 8 字节）。脚本 URL 因此绑到内容上：反代/扩展/离线缓存
// 回放旧 app.js 时，新页面要的 URL 必然不同，不会出现「新 HTML 配旧 JS」的半截页面。
func fingerprint(b []byte) string {
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:8])
}

// indexHTML 运行时把无查询串的 script src 换成带指纹的 URL（源码里保持可读、diff 干净）。
var indexHTML = func() []byte {
	s := strings.ReplaceAll(string(indexHTMLRaw), `src="theme.js"`, `src="theme.js?v=`+fingerprint(themeJS)+`"`)
	s = strings.ReplaceAll(s, `src="app.js"`, `src="app.js?v=`+fingerprint(appJS)+`"`)
	return []byte(s)
}()

// 与参考面板同级：脚本只允许同源，样式允许内联（色条宽度），禁止被嵌套。
const csp = "default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; " +
	"connect-src 'self'; img-src 'self' data:; form-action 'none'; " +
	"frame-ancestors 'none'; base-uri 'none'"

func setSecurityHeaders(w http.ResponseWriter) {
	w.Header().Set("Content-Security-Policy", csp)
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("X-Frame-Options", "DENY")
	w.Header().Set("Referrer-Policy", "no-referrer")
	w.Header().Set("Cross-Origin-Opener-Policy", "same-origin")
	w.Header().Set("Cross-Origin-Resource-Policy", "same-origin")
}

func (p *Panel) index(w http.ResponseWriter, r *http.Request) {
	setSecurityHeaders(w)
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(indexHTML)
}

func (p *Panel) appScript(w http.ResponseWriter, r *http.Request) {
	setSecurityHeaders(w)
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Content-Type", "text/javascript; charset=utf-8")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(p.appJSWithLocalKey(r))
}

// appJSWithLocalKey 返回 app.js；**只有回环请求**才在最前面注入一行「本机免登录」。
//
// 为什么在服务端注入而不是让前端自己去要 key：
//   - 前端要多发一次请求，还得处理失败路径；
//   - 注入的这行在 app.js 任何代码之前执行，localStorage 先写好，
//     storedKey() 首次读就是对的（历史上把注入追加在文件末尾，boot() 先跑，读到的还是空）。
//
// 为什么只给回环：
//   - 面板经 tailnet/公网暴露时，任何人打开页面都会拿到明文 key —— 等于把管理员钥匙
//     写在 HTML 里。回环之外必须自己输 key（或走 tailnet 的身份层）。
//   - 判据用 isLoopback(r)，与 authorized() 同一套。
//
// key 为空（未配置）时不注入：那时 authorized() 走「空密钥=只信本机」分支，
// 本来就不需要 key。
func (p *Panel) appJSWithLocalKey(r *http.Request) []byte {
	key := p.key()
	if key == "" || !isLoopback(r) {
		return appJS
	}
	// json.Marshal 而不是手拼引号：key 里出现 " 或 \ 时手拼会生成非法 JS。
	quoted, err := json.Marshal(key)
	if err != nil {
		return appJS
	}
	prelude := "(function(){try{localStorage.setItem('tw2a_key'," + string(quoted) +
		");}catch(e){}})();\n"
	// 'use strict' 必须在最前（它在 app.js 首行），插在它之后。
	if s := string(appJS); strings.HasPrefix(s, "'use strict';") {
		return []byte("'use strict';\n" + prelude + s[len("'use strict';"):])
	}
	return []byte(prelude + string(appJS))
}

func (p *Panel) themeScript(w http.ResponseWriter, r *http.Request) {
	setSecurityHeaders(w)
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Content-Type", "text/javascript; charset=utf-8")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(themeJS)
}
