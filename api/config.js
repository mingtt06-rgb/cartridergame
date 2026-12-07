// GET /api/config
// 브라우저에 공개해도 되는 값만 내려줍니다. (Gemini 키는 절대 내려주지 않고 "있는지 여부"만 알려줌)
const clean = v => String(v || '').trim().replace(/^['"`]+|['"`]+$/g, '').trim();

// 흔한 입력 실수를 자동으로 고쳐서 https://xxxx.supabase.co 형태로 만듭니다.
function normSupaUrl(raw, problems) {
  let s = clean(raw);
  if (!s) return '';
  if (/^(eyJ|sb_)/.test(s)) { problems.push('SUPABASE_URL 칸에 키(eyJ… 또는 sb_…)가 들어가 있어요. 주소(https://xxxx.supabase.co)를 넣어 주세요.'); return ''; }
  const dash = s.match(/supabase\.com\/dashboard\/project\/([a-z0-9]{10,})/i);   // 대시보드 주소를 넣은 경우
  if (dash) return `https://${dash[1].toLowerCase()}.supabase.co`;
  if (/^[a-z0-9]{15,30}$/i.test(s)) return `https://${s.toLowerCase()}.supabase.co`; // 프로젝트 ID만 넣은 경우
  if (!/^https?:\/\//i.test(s)) s = 'https://' + s;                                  // https:// 를 빠뜨린 경우
  try { return new URL(s).origin; }                                                   // /rest/v1 등 뒤에 붙은 경로 제거
  catch { problems.push(`SUPABASE_URL 값이 주소 형식이 아니에요 (현재 값 앞부분: "${clean(raw).slice(0, 12)}…"). https://xxxx.supabase.co 형식으로 넣어 주세요.`); return ''; }
}

module.exports = (req, res) => {
  const problems = [];
  const supabaseUrl = normSupaUrl(process.env.SUPABASE_URL, problems);
  const supabaseKey = clean(process.env.SUPABASE_ANON_KEY);
  if (supabaseKey && /^https?:\/\//i.test(supabaseKey)) problems.push('SUPABASE_ANON_KEY 칸에 주소가 들어가 있어요. anon(public) 키를 넣어 주세요.');
  if (process.env.SUPABASE_URL && !supabaseKey) problems.push('SUPABASE_ANON_KEY 환경 변수가 비어 있어요.');
  res.setHeader('Cache-Control', 'no-store');
  res.status(200).json({
    supabaseUrl,
    supabaseKey: /^https?:\/\//i.test(supabaseKey) ? '' : supabaseKey,
    gemini: !!clean(process.env.GEMINI_API_KEY),
    problems
  });
};
