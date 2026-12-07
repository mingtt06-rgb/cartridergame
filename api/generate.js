// POST /api/generate
// body: { material: { kind: 'text', text } | { kind: 'pdf', b64 } | { kind: 'images', images: [jpeg b64...] }, grade: 1~6, difficulty: 'low'|'mid'|'high', count: 1~50 }
// Gemini API 키는 버셀 환경 변수 GEMINI_API_KEY 에만 있고 브라우저로 나가지 않습니다.

const DEFAULT_MODEL = 'gemini-3.5-flash';
const FALLBACK_MODELS = ['gemini-3.5-flash', 'gemini-2.5-flash'];

const GRADE_GUIDE = {
  low: '초등 1~2학년: 1~2문장의 짧고 쉬운 구어체 질문. 한자어와 어려운 낱말은 최대한 쉬운 말로 바꿔. 보기도 짧고 직관적으로.',
  mid: '초등 3~4학년: 교과서 핵심 개념어를 포함해도 좋아. 원인과 결과, 개념 확인이 명확한 질문.',
  high: '초등 5~6학년: 자료 속 세부 정보 비교, 사례 적용, 간단한 추론이 필요한 문항을 포함해.'
};
const DIFF_GUIDE = {
  low: '하: 자료에 명시된 핵심 낱말이나 사실을 그대로 확인하는 기초 문항.',
  mid: '중: 핵심 개념의 뜻과 예시를 연결하거나 옳고 그름을 가리는 표준 문항.',
  high: '상: 두 가지 이상의 개념을 비교하거나 자료 내용을 바탕으로 상황을 추론하는 심화 문항.'
};

function buildPrompt(grade, difficulty, count) {
  const band = grade <= 2 ? 'low' : grade <= 4 ? 'mid' : 'high';
  return `너는 한국 초등학교 교사를 돕는 퀴즈 출제 전문가야.
위 [학습 자료]의 내용만 근거로 초등학교 ${grade}학년 학생이 풀 4지선다 퀴즈를 정확히 ${count}개 만들어.

[학년 기준] ${GRADE_GUIDE[band]}
[난이도 기준] ${DIFF_GUIDE[difficulty]}

[규칙]
- 모든 문항은 자료에 근거해야 하며 자료에 없는 사실을 지어내지 마.
- 보기는 정확히 4개, 정답은 정확히 1개. 오답은 그럴듯하되 정답과 분명히 구별되게.
- '모두 정답', '정답 없음', '①과 ②' 같은 보기는 쓰지 마. 보기 앞에 번호를 붙이지 마.
- 질문은 휴대폰 화면에서 읽기 쉽게 80자 이내, 보기는 되도록 25자 이내.
- 자료 전체를 고르게 다루고 같은 내용을 반복해서 묻지 마. 자료가 짧으면 같은 내용을 다른 각도로 물어도 돼.
- answer_index는 정답 보기의 위치(0~3). explanation은 정답 이유를 한 문장으로.
- 모든 내용은 한국어로.`;
}

module.exports = async (req, res) => {
  if (req.method !== 'POST') return res.status(405).json({ error: 'POST 요청만 받아요.' });
  const key = (process.env.GEMINI_API_KEY || '').trim();
  if (!key) return res.status(500).json({ error: '버셀 환경 변수 GEMINI_API_KEY 가 설정되지 않았어요.' });

  let body = req.body;
  if (typeof body === 'string') { try { body = JSON.parse(body); } catch { body = null; } }
  const { material, grade, difficulty, count } = body || {};
  const g = Math.round(Number(grade));
  const n = Math.round(Number(count));
  if (!material || !['text', 'pdf', 'images'].includes(material.kind)) return res.status(400).json({ error: '학습 자료가 없어요.' });
  if (!(g >= 1 && g <= 6)) return res.status(400).json({ error: '학년 값이 올바르지 않아요.' });
  if (!['low', 'mid', 'high'].includes(difficulty)) return res.status(400).json({ error: '난이도 값이 올바르지 않아요.' });
  if (!(n >= 1 && n <= 50)) return res.status(400).json({ error: '문항 수는 1~50개여야 해요.' });

  const prompt = buildPrompt(g, difficulty, n);
  let parts;
  if (material.kind === 'pdf') {
    if (typeof material.b64 !== 'string' || !material.b64 || material.b64.length > 4 * 1024 * 1024)
      return res.status(413).json({ error: 'PDF가 너무 커요. 텍스트로 붙여넣어 주세요.' });
    parts = [{ inline_data: { mime_type: 'application/pdf', data: material.b64 } }, { text: '[학습 자료]는 첨부한 PDF야.\n\n' + prompt }];
  } else if (material.kind === 'images') {
    const imgs = Array.isArray(material.images) ? material.images.filter(x => typeof x === 'string' && x) : [];
    const total = imgs.reduce((t, x) => t + x.length, 0);
    if (!imgs.length || imgs.length > 60 || total > 4.2 * 1024 * 1024) return res.status(413).json({ error: '페이지 사진이 너무 많아요. 필요한 부분만 올려 주세요.' });
    parts = [...imgs.map(d => ({ inline_data: { mime_type: 'image/jpeg', data: d } })), { text: '[학습 자료]는 첨부한 교재 페이지 사진들이야.\n\n' + prompt }];
  } else {
    const text = String(material.text || '').slice(0, 100000);
    if (text.trim().length < 30) return res.status(400).json({ error: '학습 자료 내용이 너무 짧아요.' });
    parts = [{ text: '[학습 자료]\n' + text + '\n\n' + prompt }];
  }

  const reqBody = {
    contents: [{ role: 'user', parts }],
    generationConfig: {
      temperature: 0.7, responseMimeType: 'application/json',
      responseSchema: { type: 'OBJECT', properties: { questions: { type: 'ARRAY', items: { type: 'OBJECT', properties: {
        question: { type: 'STRING' }, options: { type: 'ARRAY', items: { type: 'STRING' } },
        answer_index: { type: 'INTEGER' }, explanation: { type: 'STRING' } }, required: ['question', 'options', 'answer_index'] } } }, required: ['questions'] }
    }
  };

  const models = [...new Set([(process.env.GEMINI_MODEL || DEFAULT_MODEL).trim(), ...FALLBACK_MODELS])];
  let lastMsg = 'Gemini 호출 실패';
  for (const model of models) {
    try {
      const r = await fetch(`https://generativelanguage.googleapis.com/v1beta/models/${encodeURIComponent(model)}:generateContent`, {
        method: 'POST', headers: { 'Content-Type': 'application/json', 'x-goog-api-key': key }, body: JSON.stringify(reqBody)
      });
      const data = await r.json().catch(() => ({}));
      if (!r.ok) {
        lastMsg = data?.error?.message || ('Gemini 오류 ' + r.status);
        if (r.status === 404) continue; // 모델 이름이 바뀐 경우 다음 모델로
        if (/API key/i.test(lastMsg)) lastMsg = '버셀 환경 변수의 GEMINI_API_KEY 가 올바르지 않아요.';
        return res.status(502).json({ error: lastMsg });
      }
      const txt = (data.candidates?.[0]?.content?.parts || []).map(p => p.text || '').join('');
      let parsed;
      try { parsed = JSON.parse(txt); } catch { return res.status(502).json({ error: 'AI 응답을 해석하지 못했어요. 다시 시도해 주세요.' }); }
      return res.status(200).json({ questions: Array.isArray(parsed.questions) ? parsed.questions : [], model });
    } catch (e) {
      lastMsg = 'Gemini 서버에 연결하지 못했어요: ' + e.message;
    }
  }
  return res.status(502).json({ error: lastMsg });
};
