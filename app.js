// ============ إعدادات الاتصال ============
// المفتاح التالي «عام» ومخصص للمتصفح، ولا يسمح بقراءة الجداول مباشرة؛ كل العمليات عبر دوال محمية.
window.APP = {
  SUPABASE_URL: 'https://prqvgqfcoggbljqcgrzx.supabase.co',
  SUPABASE_KEY: 'sb_publishable_pMtCIrCW68YMkt50_bWFtA__m83B-U0',
  ORG: 'مجموعة المشكاة التعليمية',
  PLATFORM: 'تحديات المعلم الملهم'
};

// ============ أدوات عامة ============
window.rpc = async function (fn, args) {
  const r = await fetch(APP.SUPABASE_URL + '/rest/v1/rpc/' + fn, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', apikey: APP.SUPABASE_KEY },
    body: JSON.stringify(args || {})
  });
  if (!r.ok) throw new Error('HTTP ' + r.status);
  return r.json();
};
window.esc = s => String(s ?? '').replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
window.fmtTime = ms => { const s = Math.round((ms || 0) / 1000); return Math.floor(s / 60) + ':' + String(s % 60).padStart(2, '0'); };
window.fmtDate = d => d ? new Date(d).toLocaleDateString('ar-SA-u-ca-gregory', { year: 'numeric', month: 'short', day: 'numeric' }) : '—';
window.fmtDateTime = d => d ? new Date(d).toLocaleString('ar-SA-u-ca-gregory', { month: 'short', day: 'numeric', hour: '2-digit', minute: '2-digit' }) : '—';
window.toArabicDigitsOff = s => String(s).replace(/[٠-٩]/g, d => '٠١٢٣٤٥٦٧٨٩'.indexOf(d));
window.LET = 'أبجد';

// ============ الجلسة ============
window.Session = {
  get() { try { return JSON.parse(localStorage.getItem('mq_session')); } catch (e) { return null; } },
  set(v) { try { v ? localStorage.setItem('mq_session', JSON.stringify(v)) : localStorage.removeItem('mq_session'); } catch (e) {} },
  async logout() { const s = this.get(); this.set(null); try { if (s) await rpc('logout', { p_token: s.token }); } catch (e) {} location.href = 'index.html'; }
};
// يتحقق من الجلسة ونوع الحساب، ويحوّل للصفحة الصحيحة
window.requireRole = async function (role) {
  const s = Session.get();
  if (!s || !s.token) { location.replace('index.html'); return null; }
  try {
    const r = await rpc('me', { p_token: s.token });
    if (r.error) { Session.set(null); location.replace('index.html'); return null; }
    if (r.user.role !== role) { location.replace(r.user.role === 'admin' ? 'admin.html' : 'teacher.html'); return null; }
    Session.set({ token: s.token, user: r.user });
    return { token: s.token, user: r.user };
  } catch (e) { return { token: s.token, user: s.user, offline: true }; }
};

// ============ إشعار صغير ============
window.toast = function (m, bad) {
  let t = document.getElementById('toast');
  if (!t) { t = document.createElement('div'); t.id = 'toast'; t.className = 'toast'; t.setAttribute('role', 'status'); document.body.appendChild(t); }
  t.textContent = m; t.classList.toggle('bad', !!bad); t.classList.add('on');
  clearTimeout(t._h); t._h = setTimeout(() => t.classList.remove('on'), 2800);
};

// ============ عبارات تحفيزية ============
// رسوم تعبيرية (SVG) تظهر فوق كل عبارة
const G = '#4f9a45', GL = '#9fd27a', Y = '#e8c46a', YD = '#b8892a', R = '#d23a3f', W = '#ffffff';
window.ICONS = {
  sprout: `<svg viewBox="0 0 64 64"><path d="M32 54V30" stroke="${GL}" stroke-width="4" stroke-linecap="round"/><path d="M32 34C32 20 22 14 10 15c0 12 8 20 22 19z" fill="${G}"/><path d="M32 30c0-11 8-17 20-17 0 11-7 18-20 17z" fill="${GL}"/><path d="M18 50h28l-3 10H21z" fill="${R}"/><rect x="16" y="47" width="32" height="5" rx="2" fill="${Y}"/></svg>`,
  bulb: `<svg viewBox="0 0 64 64"><path d="M32 9a16 16 0 0 0-9.5 28.9c2 1.5 3.5 3.7 3.5 6.1v2h12v-2c0-2.4 1.5-4.6 3.5-6.1A16 16 0 0 0 32 9z" fill="${Y}"/><path d="M27 31l5 5 5-5" fill="none" stroke="${YD}" stroke-width="2.5" stroke-linecap="round"/><rect x="25" y="48" width="14" height="4" rx="2" fill="${GL}"/><rect x="27" y="54" width="10" height="4" rx="2" fill="${G}"/><g stroke="${W}" stroke-width="3" stroke-linecap="round"><path d="M32 1v3M8 10l3 3M56 10l-3 3M2 27h4M58 27h4"/></g></svg>`,
  rocket: `<svg viewBox="0 0 64 64"><path d="M32 4c10 8 14 20 12 34H20C18 24 22 12 32 4z" fill="${W}"/><circle cx="32" cy="22" r="6" fill="${G}" stroke="${GL}" stroke-width="2"/><path d="M20 30l-8 12h9zM44 30l8 12h-9z" fill="${R}"/><path d="M24 40h16l-3 8H27z" fill="${YD}"/><path d="M27 48c0 6 5 12 5 12s5-6 5-12z" fill="${Y}"/></svg>`,
  book: `<svg viewBox="0 0 64 64"><path d="M6 14c9-3 18-2 26 4v36c-8-6-17-7-26-4z" fill="${GL}"/><path d="M58 14c-9-3-18-2-26 4v36c8-6 17-7 26-4z" fill="${G}"/><g stroke="${W}" stroke-width="2" stroke-linecap="round" opacity=".85"><path d="M12 24c5-1 10 0 14 2M12 31c5-1 10 0 14 2M38 26c4-2 9-3 14-2M38 33c4-2 9-3 14-2"/></g><circle cx="49" cy="10" r="5" fill="${R}"/></svg>`,
  compass: `<svg viewBox="0 0 64 64"><circle cx="32" cy="32" r="26" fill="${W}" stroke="${G}" stroke-width="5"/><path d="M32 12l6 20h-12z" fill="${R}"/><path d="M32 52l-6-20h12z" fill="${YD}"/><circle cx="32" cy="32" r="4" fill="${G}"/></svg>`,
  heart: `<svg viewBox="0 0 64 64"><path d="M32 56S6 40 6 22a13 13 0 0 1 26-4 13 13 0 0 1 26 4c0 18-26 34-26 34z" fill="${R}"/><path d="M16 20a6 6 0 0 1 6-5" stroke="${W}" stroke-width="3" stroke-linecap="round" fill="none" opacity=".7"/><path d="M48 4l2 5 5 2-5 2-2 5-2-5-5-2 5-2z" fill="${Y}"/></svg>`,
  team: `<svg viewBox="0 0 64 64"><circle cx="18" cy="22" r="7" fill="${GL}"/><circle cx="46" cy="22" r="7" fill="${GL}"/><circle cx="32" cy="17" r="8" fill="${Y}"/><path d="M6 50c0-9 5-16 12-16s12 7 12 16zM34 50c0-9 5-16 12-16s12 7 12 16z" fill="${G}"/><path d="M18 54c0-11 6-20 14-20s14 9 14 20z" fill="${R}"/></svg>`,
  target: `<svg viewBox="0 0 64 64"><circle cx="30" cy="34" r="24" fill="${W}"/><circle cx="30" cy="34" r="17" fill="${R}"/><circle cx="30" cy="34" r="10" fill="${W}"/><circle cx="30" cy="34" r="4" fill="${R}"/><path d="M30 34L56 8" stroke="${YD}" stroke-width="3.5" stroke-linecap="round"/><path d="M50 6l8-2-2 8z" fill="${G}"/></svg>`,
  cap: `<svg viewBox="0 0 64 64"><path d="M32 10L2 24l30 14 30-14z" fill="${G}"/><path d="M14 30v12c0 5 8 10 18 10s18-5 18-10V30L32 38z" fill="${GL}"/><path d="M56 26v16" stroke="${Y}" stroke-width="3"/><circle cx="56" cy="45" r="4" fill="${Y}"/></svg>`,
  star: `<svg viewBox="0 0 64 64"><path d="M32 5l7.6 15.4 17 2.5-12.3 12 2.9 16.9L32 43.8l-15.2 8 2.9-16.9-12.3-12 17-2.5z" fill="${Y}"/><path d="M32 13l4.8 9.8 10.8 1.6" fill="none" stroke="${W}" stroke-width="2.5" stroke-linecap="round" opacity=".7"/><circle cx="52" cy="50" r="4" fill="${GL}"/><circle cx="11" cy="50" r="3" fill="${R}"/></svg>`,
  sun: `<svg viewBox="0 0 64 64"><g stroke="${Y}" stroke-width="4" stroke-linecap="round"><path d="M32 4v7M32 53v7M4 32h7M53 32h7M12 12l5 5M47 47l5 5M52 12l-5 5M17 47l-5 5"/></g><circle cx="32" cy="32" r="14" fill="${R}"/><path d="M25 27a9 9 0 0 1 9-6" stroke="${W}" stroke-width="3" stroke-linecap="round" fill="none" opacity=".6"/></svg>`,
  torch: `<svg viewBox="0 0 64 64"><path d="M32 4c8 9 10 15 6 22-2 3-6 4-6 4s-4-1-6-4c-4-7-2-13 6-22z" fill="${R}"/><path d="M32 14c4 5 5 9 2 13-1 1.5-2 2-2 2s-1-.5-2-2c-3-4-2-8 2-13z" fill="${Y}"/><path d="M22 32h20l-4 8H26z" fill="${YD}"/><path d="M27 40h10l-3 20h-4z" fill="${G}"/></svg>`,
  mountain: `<svg viewBox="0 0 64 64"><path d="M2 56l20-30 9 13 8-11 23 28z" fill="${G}"/><path d="M22 26l6 9-4 3-3-4-4 4-3-2z" fill="${W}"/><path d="M39 17v13" stroke="${YD}" stroke-width="3" stroke-linecap="round"/><path d="M39 17h14l-4 4 4 4H39z" fill="${R}"/><path d="M2 56h60" stroke="${GL}" stroke-width="3" stroke-linecap="round"/></svg>`,
  gem: `<svg viewBox="0 0 64 64"><path d="M16 10h32l12 16-28 32L4 26z" fill="${GL}"/><path d="M4 26h56L32 58z" fill="${G}"/><path d="M16 10l8 16 8-16 8 16 8-16M24 26l8 32 8-32" fill="none" stroke="${W}" stroke-width="2" opacity=".7"/><path d="M52 4l1.6 4 4 1.6-4 1.6-1.6 4-1.6-4-4-1.6 4-1.6z" fill="${Y}"/></svg>`,
  trophy: `<svg viewBox="0 0 64 64"><path d="M18 8h28v14a14 14 0 0 1-28 0z" fill="${Y}"/><path d="M18 12H8c0 10 5 15 12 16M46 12h10c0 10-5 15-12 16" fill="none" stroke="${YD}" stroke-width="3.5"/><rect x="28" y="36" width="8" height="10" fill="${YD}"/><rect x="18" y="46" width="28" height="9" rx="3" fill="${G}"/><path d="M32 13l2.5 5 5.5.8-4 3.9 1 5.5-5-2.7-5 2.7 1-5.5-4-3.9 5.5-.8z" fill="${W}"/></svg>`,
  steps: `<svg viewBox="0 0 64 64"><rect x="6" y="40" width="16" height="18" rx="3" fill="${G}"/><rect x="24" y="28" width="16" height="30" rx="3" fill="${Y}"/><rect x="42" y="14" width="16" height="44" rx="3" fill="${R}"/><g fill="${W}" font-family="sans-serif" font-weight="700" font-size="11" text-anchor="middle"><text x="14" y="53">1</text><text x="32" y="47">2</text><text x="50" y="40">3</text></g><path d="M10 30c6-12 18-18 30-20" fill="none" stroke="${GL}" stroke-width="3" stroke-dasharray="4 4" stroke-linecap="round"/><path d="M38 6l5 4-6 3" fill="none" stroke="${GL}" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"/></svg>`,
  brain: `<svg viewBox="0 0 64 64"><path d="M30 10c-5-4-13-2-14 4-6 1-9 7-6 12-4 4-3 11 2 13-1 6 4 11 10 10 2 4 6 5 8 3z" fill="${GL}"/><path d="M34 10c5-4 13-2 14 4 6 1 9 7 6 12 4 4 3 11-2 13 1 6-4 11-10 10-2 4-6 5-8 3z" fill="${G}"/><path d="M32 9v44M20 22c3 0 5 2 5 5M17 36c4-1 7 1 8 4M44 22c-3 0-5 2-5 5M47 36c-4-1-7 1-8 4" fill="none" stroke="${W}" stroke-width="2.5" stroke-linecap="round" opacity=".85"/><circle cx="52" cy="6" r="4" fill="${Y}"/></svg>`,
  bolt: `<svg viewBox="0 0 64 64"><circle cx="32" cy="32" r="27" fill="${W}"/><path d="M36 6L14 36h15l-4 22 23-31H33z" fill="${Y}" stroke="${YD}" stroke-width="2.5" stroke-linejoin="round"/><path d="M8 50l6-4M56 14l-6 4" stroke="${R}" stroke-width="3.5" stroke-linecap="round"/></svg>`,
  puzzle: `<svg viewBox="0 0 64 64"><rect x="4" y="22" width="18" height="20" rx="4" fill="${G}"/><rect x="23" y="16" width="18" height="20" rx="4" fill="${Y}" transform="rotate(-8 32 26)"/><rect x="42" y="24" width="18" height="20" rx="4" fill="${R}"/><path d="M8 52h48" stroke="${GL}" stroke-width="4" stroke-linecap="round"/><g fill="${W}"><circle cx="13" cy="32" r="3"/><circle cx="32" cy="26" r="3"/><circle cx="51" cy="34" r="3"/></g></svg>`
};
// أنواع المسابقات
window.KINDS = {
  mcq: { n: 'اختيار من متعدد', i: 'target', d: 'سؤال بأربعة خيارات وإجابة واحدة صحيحة', unit: 'سؤال' },
  tf: { n: 'صح أم خطأ السريع', i: 'bolt', d: 'عبارات سريعة يحكم عليها المعلم بصح أو خطأ في ثوانٍ', unit: 'عبارة' },
  scramble: { n: 'رتّب الحروف', i: 'puzzle', d: 'حروف مبعثرة يرتّبها المعلم ليكوّن الكلمة بمساعدة تلميح', unit: 'كلمة' },
  memory: { n: 'اختبر ذاكرتك', i: 'brain', d: 'بطاقات مقلوبة يطابق فيها المعلم كل مصطلح بمعناه قبل انتهاء الوقت', unit: 'زوج' },
  guess: { n: 'خمّن المعلم', i: 'team', d: 'معلومة طريفة يشاركها زميل، وعلى المعلمين تخمين صاحبها', unit: 'سؤال' },
  order: { n: 'رتّب الخطوات', i: 'steps', d: 'خطوات مبعثرة يرتّبها المعلم بالتسلسل الصحيح', unit: 'مهمة' }
};
window.DEPTS = ['الدراسات الإسلامية','اللغة العربية','الرياضيات','العلوم','اللغة الإنجليزية','الدراسات الاجتماعية','التقنية الرقمية','التربية البدنية','التربية الفنية','الإدارة والإرشاد','أخرى'];
// التواصل والدعم
window.SUPPORT = { name: 'أ. محمد الخولي', phone: '0594959948' };
window.supportHTML = () => `<div class="support"><span class="sp-t">للتواصل والدعم</span><b>${SUPPORT.name}</b><span class="sp-a"><a class="l" href="tel:${SUPPORT.phone}" dir="ltr">${SUPPORT.phone}</a><a class="wa" href="https://wa.me/966${SUPPORT.phone.slice(1)}" target="_blank" rel="noopener">واتساب</a></span></div>`;
window.NEXT_MSGS = ['التحدي القادم ينتظر بصمتك، فكن مستعداً!','كل تحدٍّ فرصة جديدة لتتألق، ترقّب الجولة القادمة','الصدارة تنتظر المجتهدين، استعد للتحدي القادم','شكراً لروحك المبادِرة، والمنافسة القادمة أقوى وأمتع'];
window.kindOf = c => KINDS[(c && c.kind) || 'mcq'] || KINDS.mcq;
window.QUOTES = [
  { t: 'المعلم المُلهِم يصنع أجيالاً تصنع المستقبل', i: 'sprout' },
  { t: 'كل سؤال فرصة لنتعلم شيئاً جديداً', i: 'bulb' },
  { t: 'التميّز رحلة، وأنت اليوم في بدايتها', i: 'rocket' },
  { t: 'معرفتك المهنية هي أثمن أدواتك داخل الفصل', i: 'book' },
  { t: 'التعلّم المستمر سرّ المعلم المتجدد', i: 'compass' },
  { t: 'أثرك في طلابك يبدأ من شغفك بالتعلّم', i: 'heart' },
  { t: 'نتعلّم معاً… لننمو معاً', i: 'team' },
  { t: 'الثقة تُبنى بالمعرفة، والمعرفة تُبنى بالممارسة', i: 'target' },
  { t: 'المعلم الذي يتعلم كل يوم يعلّم أفضل كل يوم', i: 'cap' },
  { t: 'تعليم… وأكثر', i: 'trophy' },
  { t: 'الإبداع يبدأ بسؤال، والتميّز يبدأ بخطوة', i: 'star' },
  { t: 'كل يوم في الفصل فرصة جديدة لصناعة أثر', i: 'sun' },
  { t: 'المعلم الشغوف يشعل في طلابه حب المعرفة', i: 'torch' },
  { t: 'معاً نرتقي بالتعليم إلى آفاق جديدة', i: 'mountain' },
  { t: 'استثمر في معرفتك، فهي الكنز الذي يكبر كلما أعطيت', i: 'gem' }
];
// تعرض العبارة ورسمتها، وتبقى كل عبارة 10 ثوانٍ افتراضياً
window.rotateQuotes = function (el, ms, iconEl) {
  if (!el) return;
  let i = Math.floor(Math.random() * QUOTES.length);
  const set = () => {
    el.classList.remove('show'); if (iconEl) iconEl.classList.remove('show');
    setTimeout(() => {
      const q = QUOTES[i]; el.textContent = q.t;
      if (iconEl) { iconEl.innerHTML = ICONS[q.i]; iconEl.classList.add('show'); }
      el.classList.add('show'); i = (i + 1) % QUOTES.length;
    }, 450);
  };
  set(); return setInterval(set, ms || 10000);
};

// ============ الخلفية المتحركة: شبكة عصبية (ذكاء اصطناعي) ============
window.aiBackground = function (canvas, opts) {
  if (!canvas) return;
  const o = Object.assign({ density: 0.00009, color: '154,205,110', gold: '226,184,92', link: 150 }, opts || {});
  const ctx = canvas.getContext('2d'), reduce = matchMedia('(prefers-reduced-motion: reduce)').matches;
  let W, H, P = [], dpr = Math.min(2, window.devicePixelRatio || 1), pulses = [];
  function size() {
    W = canvas.clientWidth; H = canvas.clientHeight; canvas.width = W * dpr; canvas.height = H * dpr; ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    const n = Math.max(28, Math.min(110, Math.round(W * H * o.density)));
    P = Array.from({ length: n }, () => ({ x: Math.random() * W, y: Math.random() * H, vx: (Math.random() - .5) * .35, vy: (Math.random() - .5) * .35, r: 1.2 + Math.random() * 2.2, g: Math.random() < .15 }));
  }
  function frame() {
    ctx.clearRect(0, 0, W, H);
    for (const p of P) { if (!reduce) { p.x += p.vx; p.y += p.vy; } if (p.x < 0 || p.x > W) p.vx *= -1; if (p.y < 0 || p.y > H) p.vy *= -1; }
    for (let i = 0; i < P.length; i++) for (let j = i + 1; j < P.length; j++) {
      const a = P[i], b = P[j], d = Math.hypot(a.x - b.x, a.y - b.y);
      if (d < o.link) { ctx.strokeStyle = `rgba(${o.color},${(1 - d / o.link) * .28})`; ctx.lineWidth = 1; ctx.beginPath(); ctx.moveTo(a.x, a.y); ctx.lineTo(b.x, b.y); ctx.stroke(); }
    }
    if (!reduce && Math.random() < .05 && P.length) { const a = P[Math.floor(Math.random() * P.length)]; const b = P.reduce((m, p) => p !== a && Math.hypot(p.x - a.x, p.y - a.y) < o.link && (!m || Math.random() < .3) ? p : m, null); if (b) pulses.push({ a, b, t: 0 }); }
    pulses = pulses.filter(s => s.t <= 1);
    for (const s of pulses) { s.t += .025; const x = s.a.x + (s.b.x - s.a.x) * s.t, y = s.a.y + (s.b.y - s.a.y) * s.t; ctx.fillStyle = `rgba(${o.gold},.95)`; ctx.beginPath(); ctx.arc(x, y, 2.4, 0, 7); ctx.fill(); }
    for (const p of P) { ctx.fillStyle = p.g ? `rgba(${o.gold},.9)` : `rgba(${o.color},.75)`; ctx.beginPath(); ctx.arc(p.x, p.y, p.r, 0, 7); ctx.fill(); }
    if (!reduce) requestAnimationFrame(frame);
  }
  const ro = new ResizeObserver(() => { size(); if (reduce) frame(); }); ro.observe(canvas);
  size(); frame();
};

// تحويل الأرقام الهندية تلقائياً في حقول الجوال
document.addEventListener('input', e => { if (e.target.matches && e.target.matches('[data-phone]')) e.target.value = toArabicDigitsOff(e.target.value).replace(/[^\d+]/g, ''); });

// ============ عنوان المسابقة على سطرين ============
// السطر الأول: الاسم قبل النقطتين، والسطر الثاني: الباقي بحجم يناسب سطراً واحداً
window.titleHTML = function (t) {
  const i = String(t).indexOf(':');
  if (i < 0) return `<span class="t1">${esc(t)}</span>`;
  return `<span class="t1">${esc(t.slice(0, i).trim())}</span><span class="t2">${esc(t.slice(i + 1).trim())}</span>`;
};
window.fitTitles = function () {
  document.querySelectorAll('.ctitle .t2').forEach(el => {
    el.style.fontSize = '';
    let fs = parseFloat(getComputedStyle(el).fontSize), n = 0;
    while (el.scrollWidth > el.clientWidth + 1 && fs > 11 && n++ < 40) { fs -= 0.5; el.style.fontSize = fs + 'px'; }
  });
};
window.addEventListener('resize', () => { clearTimeout(window._ft); window._ft = setTimeout(fitTitles, 150); });

// ============ أصوات خفيفة للإجابة ============
window.Sound = (() => {
  let ctx = null;
  const get = () => { try { ctx = ctx || new (window.AudioContext || window.webkitAudioContext)(); if (ctx.state === 'suspended') ctx.resume(); } catch (e) { ctx = null; } return ctx; };
  function tone(freq, start, dur, type, vol) {
    const c = get(); if (!c) return;
    const t = c.currentTime + start, o = c.createOscillator(), g = c.createGain();
    o.type = type; o.frequency.setValueAtTime(freq, t);
    g.gain.setValueAtTime(0.0001, t); g.gain.exponentialRampToValueAtTime(vol, t + 0.02); g.gain.exponentialRampToValueAtTime(0.0001, t + dur);
    o.connect(g); g.connect(c.destination); o.start(t); o.stop(t + dur + 0.05);
  }
  return {
    unlock() { get(); },
    // تكّة خافتة في الثواني الخمس الأخيرة، ترتفع قليلاً كلما اقترب النهاية
    tick(n) { tone(n <= 2 ? 880 : 740, 0, 0.07, 'sine', n <= 2 ? 0.07 : 0.05); },
    // نغمة محايدة لحفظ الإجابة دون كشف صحتها
    saved() { tone(587.33, 0, 0.12, 'sine', 0.09); tone(783.99, 0.08, 0.16, 'sine', 0.07); },
    // انتهاء الوقت: نغمة هادئة منخفضة
    timeup() { tone(392, 0, 0.25, 'sine', 0.08); },
    // نغمتان صاعدتان ناعمتان
    right() { tone(659.25, 0, 0.18, 'sine', 0.18); tone(987.77, 0.12, 0.32, 'sine', 0.16); },
    // نغمتان هابطتان منخفضتان
    wrong() { tone(220, 0, 0.2, 'triangle', 0.16); tone(164.81, 0.16, 0.32, 'triangle', 0.14); }
  };
})();

// ============ الشارات والمراكز ============
window.rankClass = r => r === 1 ? 'gold' : r === 2 ? 'silver' : r === 3 ? 'bronze' : '';
window.rankLabel = r => r === 1 ? 'المركز الأول' : r === 2 ? 'المركز الثاني' : r === 3 ? 'المركز الثالث' : 'ترتيبك';
// وسام صغير للمراكز الثلاثة الأولى في الجداول، ورقم عادي لغيرها
window.medal = r => r >= 1 && r <= 3 ? `<span class="mdl ${rankClass(r)}" title="${rankLabel(r)}">${r}</span>` : String(r);
// شارات الإنجاز تحت النتيجة
window.achievements = m => {
  if (!m || m.score == null) return '';
  const b = [], p = m.total ? m.score / m.total : 0;
  if (m.rank === 1) b.push(['gold', 'بطل التحدي']);
  else if (m.rank && m.rank <= 3) b.push(['silver', 'من الأوائل']);
  if (p === 1) b.push(['green', 'العلامة الكاملة']);
  else if (p >= .9) b.push(['green', 'أداء متميز']);
  else if (p >= .75) b.push(['green', 'أداء رائع']);
  return b.length ? `<div class="badges">${b.map(x => `<span class="bdg ${x[0]}">${x[1]}</span>`).join('')}</div>` : '';
};

// ============ كأس ملوّن للصدارة ============
window.trophy = function (c) {
  const P = { gold: ['#f7dd8a', '#d4a23a', '#9a6f15'], silver: ['#f4f6f7', '#b4bcc2', '#6f7a82'], bronze: ['#f3c9a0', '#c27d43', '#7e4a1f'] }[c] || ['#ddd', '#aaa', '#777'];
  const id = 'tg' + c + Math.random().toString(36).slice(2, 7);
  return `<svg class="trophy" viewBox="0 0 64 64" aria-hidden="true"><defs><linearGradient id="${id}" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stop-color="${P[0]}"/><stop offset="1" stop-color="${P[1]}"/></linearGradient></defs>
  <path d="M16 10H6c0 12 6 18 14 19M48 10h10c0 12-6 18-14 19" fill="none" stroke="${P[2]}" stroke-width="3.5" stroke-linecap="round"/>
  <path d="M16 6h32v16a16 16 0 0 1-32 0z" fill="url(#${id})"/>
  <path d="M22 9v12a10 10 0 0 0 4 8" fill="none" stroke="#fff" stroke-width="2.5" stroke-linecap="round" opacity=".6"/>
  <rect x="28" y="37" width="8" height="9" fill="${P[1]}"/><rect x="18" y="46" width="28" height="10" rx="3" fill="${P[2]}"/>
  <path d="M32 12l2.4 4.9 5.4.8-3.9 3.8.9 5.4-4.8-2.6-4.8 2.6.9-5.4-3.9-3.8 5.4-.8z" fill="#fff" opacity=".9"/></svg>`;
};

// ============ تثبيت المنصة كتطبيق على الجوال أو الكمبيوتر ============
(function () {
  if ('serviceWorker' in navigator && location.protocol === 'https:') navigator.serviceWorker.register('sw.js').catch(() => {});
  const standalone = () => matchMedia('(display-mode: standalone)').matches || navigator.standalone === true;
  const isIOS = /iphone|ipad|ipod/i.test(navigator.userAgent) || (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1);
  let deferred = null;
  const buttons = () => document.querySelectorAll('[data-install]');
  const showButtons = on => buttons().forEach(b => b.classList.toggle('hide', !on));
  window.addEventListener('beforeinstallprompt', e => { e.preventDefault(); deferred = e; if (!standalone()) showButtons(true); });
  window.addEventListener('appinstalled', () => { deferred = null; showButtons(false); toast('تم تثبيت التطبيق، تجده بين تطبيقات جوالك'); });
  function guide() {
    const steps = isIOS
      ? ['افتح المنصة في متصفح <b>Safari</b>.', 'اضغط زر <b>المشاركة</b> <span class="ios-share">⬆</span> أسفل الشاشة.', 'اختر <b>«إضافة إلى الشاشة الرئيسية»</b>.', 'اضغط <b>«إضافة»</b>، فتظهر أيقونة المنصة بين تطبيقاتك.']
      : ['افتح قائمة المتصفح <b>⋮</b> أعلى الشاشة.', 'اختر <b>«تثبيت التطبيق»</b> أو <b>«إضافة إلى الشاشة الرئيسية»</b>.', 'اضغط <b>«تثبيت»</b>، فتظهر أيقونة المنصة بين تطبيقاتك.'];
    let m = document.getElementById('installGuide');
    if (!m) { m = document.createElement('div'); m.id = 'installGuide'; m.className = 'modal'; document.body.appendChild(m); m.addEventListener('click', e => { if (e.target === m || e.target.closest('[data-close]')) m.classList.add('hide'); }); }
    m.innerHTML = `<div class="card" style="max-width:440px;color:var(--ink)"><div class="card-h"><h2>تثبيت التطبيق</h2><button class="sm" data-close>إغلاق</button></div><div class="center"><img src="icon-192.png" alt="" width="72" style="border-radius:18px;box-shadow:0 6px 18px rgba(0,0,0,.15)"></div><ol class="inst-steps">${steps.map(s => `<li>${s}</li>`).join('')}</ol><p class="muted small center" style="margin:0">بعد التثبيت تفتح المنصة بلمسة واحدة مثل أي تطبيق.</p></div>`;
    m.classList.remove('hide');
  }
  document.addEventListener('click', async e => {
    const b = e.target.closest('[data-install]'); if (!b) return;
    if (deferred) { deferred.prompt(); const r = await deferred.userChoice.catch(() => null); deferred = null; if (r && r.outcome === 'accepted') showButtons(false); return; }
    guide();
  });
  // على الآيفون لا يوجد طلب تثبيت تلقائي، فنُظهر الزر مع الإرشادات
  const isMobile = isIOS || /android|mobile/i.test(navigator.userAgent);
  const ready = () => { if (!standalone() && (isMobile || deferred)) showButtons(true); };
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', ready); else ready();
})();
