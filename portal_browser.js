'use strict';
/**
 * portal_browser.js —— 校园网门户（p.cpu.edu.cn / Dr.COM ePortal）浏览器自动化
 *
 * 用真实浏览器打开门户页，按人类鼠标轨迹点击「注销」，再在登录页输入账号密码点击「登录」。
 * 由 campus_login.ps1 调用，不单独使用。
 *
 * 用法：
 *   set PORTAL_USER=xxx & set PORTAL_PASS=xxx
 *   node portal_browser.js --mode relogin|logout|login [--headed] [--debug-dir 目录] [--timeout 毫秒]
 *
 * 输出：stdout 最后一行固定为 RESULT:{json}
 *   {"ok":true,"stage":"done","detail":"...","loggedOut":true,"loggedIn":true}
 * 退出码：0 成功 / 2 找不到页面元素 / 3 页面导航超时 / 4 登录被拒绝 / 5 浏览器启动失败
 */

const fs = require('fs');
const path = require('path');
const { chromium } = require('playwright-core');

const PORTAL_URL = 'https://p.cpu.edu.cn/';

const LOGOUT_SELECTORS = [
    'input[name="logout"]',
    'input[type="button"][onclick*="wc"]',
    'input[type="button"][value*="注"]',
    'button:has-text("注销")',
    'a:has-text("注销")'
];

const LOGIN_FIELD_SELECTORS = ['input[name="upass"]', 'input[type="password"]'];

// 点「注销」后会弹出 layer.js 的确认层（不是原生 confirm），必须再点一次「确定」
const CONFIRM_SELECTORS = [
    '.layui-layer-btn0',
    '.layui-layer-dialog .layui-layer-btn a:has-text("确定")',
    'a:has-text("确定")',
    'button:has-text("确定")',
    'input[value="确定"]'
];

const USER_SELECTORS = [
    'input[name="DDDDD"]',
    'input[name="username"]',
    'input[id="username"]',
    'input[type="text"]'
];

const LOGIN_BUTTON_SELECTORS = [
    'input[name="0MKKey"]',
    'input[type="button"][value*="登"]',
    'input[type="submit"]',
    'button:has-text("登录")',
    'a:has-text("登录")'
];

function parseArgs(argv) {
    const out = {};
    for (let i = 0; i < argv.length; i++) {
        const a = argv[i];
        if (!a.startsWith('--')) continue;
        const key = a.slice(2);
        const next = argv[i + 1];
        if (next === undefined || next.startsWith('--')) out[key] = true;
        else { out[key] = next; i++; }
    }
    return out;
}

const ARGS = parseArgs(process.argv.slice(2));
const MODE = String(ARGS.mode || 'relogin');
const HEADED = ARGS.headed === true || ARGS.headed === 'true';
const DEBUG_DIR = ARGS['debug-dir'] ? String(ARGS['debug-dir']) : '';
const TIMEOUT = parseInt(ARGS.timeout || '45000', 10);
const USER = process.env.PORTAL_USER || '';
const PASS = process.env.PORTAL_PASS || '';
const SUFFIX = process.env.PORTAL_SUFFIX || '';

const sleep = (ms) => new Promise(r => setTimeout(r, ms));
const rnd = (min, max) => min + Math.random() * (max - min);

// 页面弹出的 alert/confirm 全部自动确认，并记录文本用于判定登录失败原因
const DIALOGS = [];

function log(msg) { process.stderr.write(`[browser] ${msg}\n`); }

function finish(payload, code) {
    process.stdout.write('RESULT:' + JSON.stringify(payload) + '\n');
    process.exit(code);
}

async function softFind(page, selectors, timeoutMs) {
    const deadline = Date.now() + timeoutMs;
    do {
        for (const sel of selectors) {
            try {
                const loc = page.locator(sel).first();
                if (await loc.count() > 0 && await loc.isVisible()) return { loc, sel };
            } catch { }
        }
        if (Date.now() < deadline) await sleep(250);
    } while (Date.now() < deadline);
    return null;
}

async function waitAnyVisible(page, selectors, timeoutMs, label) {
    const found = await softFind(page, selectors, timeoutMs);
    if (!found) throw new Error(`等待${label}超时（${timeoutMs}ms）`);
    return found;
}

/** 拟人点击：鼠标从页面左上角分两段移动过去，按下前停顿，带随机抖动 */
async function humanClick(page, locator, label) {
    try { await locator.scrollIntoViewIfNeeded({ timeout: 3000 }); } catch { }
    const box = await locator.boundingBox();
    if (!box) throw new Error(`「${label}」不可见，无法点击`);
    const targetX = box.x + box.width * rnd(0.35, 0.65);
    const targetY = box.y + box.height * rnd(0.4, 0.6);

    await page.mouse.move(rnd(60, 240), rnd(60, 240));
    await sleep(rnd(90, 200));
    await page.mouse.move(targetX - rnd(15, 45), targetY - rnd(10, 30), { steps: Math.round(rnd(12, 20)) });
    await sleep(rnd(60, 140));
    await page.mouse.move(targetX, targetY, { steps: Math.round(rnd(5, 9)) });
    await sleep(rnd(140, 320));
    await page.mouse.down();
    await sleep(rnd(60, 130));
    await page.mouse.up();
    log(`已点击「${label}」（坐标 ${Math.round(targetX)},${Math.round(targetY)}）`);
}

/** 拟人输入：逐字符敲入，每个字符间隔随机 */
async function humanType(page, locator, text, label) {
    await humanClick(page, locator, label);
    await sleep(rnd(160, 380));
    try {
        await locator.press('Control+A');
        await locator.press('Delete');
    } catch { }
    for (const ch of text) {
        await page.keyboard.type(ch);
        await sleep(rnd(40, 130));
    }
    await sleep(rnd(120, 260));
}

async function dump(page, tag) {
    if (!DEBUG_DIR) return;
    try {
        fs.mkdirSync(DEBUG_DIR, { recursive: true });
        const stamp = new Date().toISOString().replace(/[:.]/g, '-');
        const base = path.join(DEBUG_DIR, `${tag}_${stamp}`);
        await page.screenshot({ path: `${base}.png`, fullPage: true });
        fs.writeFileSync(`${base}.html`, await page.content(), 'utf8');
        log(`调试快照已保存：${base}.png / .html`);
    } catch (e) { log(`保存调试快照失败：${e.message}`); }
}

async function launchBrowser() {
    const channels = ['msedge', 'chrome'];
    const errors = [];
    for (const channel of channels) {
        try {
            const browser = await chromium.launch({
                channel,
                headless: !HEADED,
                args: ['--ignore-certificate-errors', '--disable-blink-features=AutomationControlled']
            });
            log(`已启动浏览器：${channel}（${HEADED ? '有界面' : '无界面'}）`);
            return browser;
        } catch (e) {
            errors.push(`${channel}: ${e.message.split('\n')[0]}`);
        }
    }
    const err = new Error('无法启动 Edge/Chrome：' + errors.join(' | '));
    err.code = 5;
    throw err;
}

async function newPage(browser) {
    const ctx = await browser.newContext({
        locale: 'zh-CN',
        viewport: { width: 1280, height: 900 },
        ignoreHTTPSErrors: true,
        userAgent: 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36 Edg/131.0.0.0'
    });
    // 去掉 navigator.webdriver 痕迹，避免被识别成自动化流量
    await ctx.addInitScript(() => {
        try { Object.defineProperty(navigator, 'webdriver', { get: () => undefined }); } catch { }
    });
    const page = await ctx.newPage();
    page.setDefaultTimeout(15000);
    page.on('dialog', async d => {
        DIALOGS.push(d.message());
        try { await d.accept(); } catch { }
    });
    return page;
}

async function openPortal(page) {
    log(`打开门户：${PORTAL_URL}`);
    await page.goto(PORTAL_URL, { waitUntil: 'domcontentloaded', timeout: 30000 });
    await waitAnyVisible(page, [...LOGOUT_SELECTORS, ...LOGIN_FIELD_SELECTORS], 25000, '门户页面渲染');
}

async function doLogout(page) {
    const btn = await softFind(page, LOGOUT_SELECTORS, 8000);
    if (!btn) {
        if (await softFind(page, LOGIN_FIELD_SELECTORS, 3000)) {
            log('当前已是登录页（本来就处于注销状态）');
            return { ok: true, stage: 'already-logged-out' };
        }
        throw new Error('页面既没有「注销」按钮，也不是登录页');
    }

    // 注销按钮可能弹 confirm，已由全局 dialog 处理自动确认
    await humanClick(page, btn.loc, '注销按钮');

    // 门户用的是 layer.js 弹层：「提示 / 确定注销并解绑MMac?」→ 需要再点一次「确定」
    await sleep(rnd(400, 900));
    const confirmBtn = await softFind(page, CONFIRM_SELECTORS, 8000);
    if (confirmBtn) {
        await humanClick(page, confirmBtn.loc, '注销确认按钮');
    } else {
        log('未出现确认弹层，继续等待注销结果');
    }

    // 点击后等待登录表单出现，最多 30 秒
    let found = await softFind(page, LOGIN_FIELD_SELECTORS, 30000);
    if (!found) {
        log('点击后未出现登录表单，重新加载门户再判定一次');
        await openPortal(page);
        found = await softFind(page, LOGIN_FIELD_SELECTORS, 8000);
    }
    if (!found) {
        await dump(page, 'logout-failed');
        return { ok: false, stage: 'logout-unconfirmed', detail: '点击注销后未出现登录表单' };
    }
    log('注销完成，已显示登录表单');
    return { ok: true, stage: 'logged-out' };
}

async function selectCarrier(page, suffix) {
    if (!SUFFIX) return;
    const label = suffix === '@dx' ? '电信' : suffix === '@lt' ? '联通' : '';
    if (!label) return;
    try {
        const radio = page.locator(`label:has-text("${label}"), span:has-text("${label}")`).first();
        if (await radio.count() > 0 && await radio.isVisible()) {
            await humanClick(page, radio, `运营商「${label}」`);
        }
    } catch { }
}

async function doLogin(page) {
    if (!USER || !PASS) throw new Error('缺少账号或密码（环境变量 PORTAL_USER / PORTAL_PASS）');

    await waitAnyVisible(page, LOGIN_FIELD_SELECTORS, 15000, '登录表单');
    await selectCarrier(page, SUFFIX);

    const userField = await waitAnyVisible(page, USER_SELECTORS, 10000, '账号输入框');
    await humanType(page, userField.loc, USER, '账号输入框');

    const passField = await waitAnyVisible(page, LOGIN_FIELD_SELECTORS, 8000, '密码输入框');
    await humanType(page, passField.loc, PASS, '密码输入框');

    const btn = await waitAnyVisible(page, LOGIN_BUTTON_SELECTORS, 8000, '登录按钮');
    const dialogMark = DIALOGS.length;   // 只关心点击登录之后弹出的提示
    await humanClick(page, btn.loc, '登录按钮');

    return await waitLoginResult(page, dialogMark);
}

async function waitLoginResult(page, dialogMark) {
    const newDialogs = () => DIALOGS.slice(dialogMark);
    page.on('dialog', async d => { dialogs.push(d.message()); try { await d.accept(); } catch { } });

    const deadline = Date.now() + 30000;
    while (Date.now() < deadline) {
        await sleep(600);
        let text = '';
        try { text = await page.evaluate(() => document.body.innerText || ''); } catch { }

        if (/成功登录|已成功登录/.test(text)) {
            log('页面提示已成功登录');
            return { ok: true, stage: 'logged-in' };
        }
        if (await softFind(page, LOGOUT_SELECTORS, 300)) {
            log('页面已出现「注销」按钮，判定登录成功');
            return { ok: true, stage: 'logged-in' };
        }
        if (/密码错误|账号或密码|认证失败|用户名不存在|已欠费|停机/.test(text) || dialogs.length) {
            const msg = (dialogs.join(' / ') || text.replace(/\s+/g, ' ').slice(0, 120)).trim();
            log(`登录被拒绝：${msg}`);
            return { ok: false, stage: 'login-rejected', detail: msg || '登录被拒绝' };
        }
    }
    const msg = dialogs.join(' / ') || '等待登录结果超时';
    log(`登录结果未知：${msg}`);
    return { ok: false, stage: 'login-timeout', detail: msg };
}

(async () => {
    let browser;
    let page;
    const result = { ok: false, stage: 'start', detail: '', loggedOut: false, loggedIn: false, mode: MODE };

    try {
        if (!['relogin', 'logout', 'login', 'probe'].includes(MODE)) throw new Error(`未知模式：${MODE}`);
        browser = await launchBrowser();
        page = await newPage(browser);
        await openPortal(page);

        // probe：只观察页面元素，不做任何点击（排错用）
        if (MODE === 'probe') {
            const logoutBtn = await softFind(page, LOGOUT_SELECTORS, 3000);
            const loginForm = await softFind(page, LOGIN_FIELD_SELECTORS, 3000);
            const text = await page.evaluate(() => (document.body.innerText || '').replace(/\s+/g, ' ').slice(0, 200));
            result.ok = true;
            result.stage = 'probe';
            result.detail = JSON.stringify({
                title: await page.title(),
                logoutButton: logoutBtn ? logoutBtn.sel : null,
                loginForm: loginForm ? loginForm.sel : null,
                text
            });
            if (ARGS.debug === true) await dump(page, 'probe');
            finish(result, 0);
            return;
        }

        if (MODE === 'logout' || MODE === 'relogin') {
            const out = await doLogout(page);
            result.stage = out.stage;
            result.loggedOut = !!out.ok;
            if (!out.ok) {
                await dump(page, 'logout-unconfirmed');
                finish({ ...result, detail: out.detail || '注销未确认' }, 2);
                return;
            }
            result.loggedOut = true;
        }

        if (MODE === 'login' || MODE === 'relogin') {
            const out = await doLogin(page);
            result.loggedIn = !!out.ok;
            result.stage = out.stage;
            if (!out.ok) {
                await dump(page, 'login-rejected');
                finish({ ...result, detail: out.detail || '登录失败' }, 4);
                return;
            }
            if (ARGS.debug === true) await dump(page, 'login-ok');
        }

        result.ok = true;
        result.detail = '完成';
        finish(result, 0);
    } catch (e) {
        result.detail = e.message || String(e);
        if (page) await dump(page, 'error');
        const code = e.code === 5 ? 5 : /超时/.test(result.detail) ? 3 : 2;
        finish(result, code);
    } finally {
        if (browser) { try { await browser.close(); } catch { } }
    }
})();
