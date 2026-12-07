// GET /api/config
// 브라우저에 공개해도 되는 값만 내려줍니다. (Gemini 키는 절대 내려주지 않고 "있는지 여부"만 알려줌)
module.exports = (req, res) => {
  res.setHeader('Cache-Control', 'no-store');
  res.status(200).json({
    supabaseUrl: (process.env.SUPABASE_URL || '').trim().replace(/\/+$/, ''),
    supabaseKey: (process.env.SUPABASE_ANON_KEY || '').trim(),
    gemini: !!(process.env.GEMINI_API_KEY || '').trim()
  });
};
