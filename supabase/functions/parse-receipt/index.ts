import { createClient } from "npm:@supabase/supabase-js@2";

// 영수증·결제내역 사진을 Gemini로 읽어 지출 후보 목록(JSON)으로 돌려주는 함수.
// GEMINI_API_KEY 는 Supabase 비밀값(Secrets)에만 저장되고 브라우저로는 나가지 않는다.
// (Supabase 프로젝트에 이미 배포되어 있음. 이 파일은 기록용 사본)
const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (o: unknown, status = 200) =>
  new Response(JSON.stringify(o), { status, headers: { ...CORS, "Content-Type": "application/json" } });

const CATS = ["숙소", "장보기", "식사", "입장료", "기타"];
const USER_LIMIT = 60;   // 사용자(기기)당 하루 요청 수
const TOTAL_LIMIT = 400; // 전체 하루 요청 수
const MAX_IMAGES = 4;
const MAX_B64 = 3_000_000;

function prompt(today: string, start?: string, end?: string) {
  return `너는 한국의 영수증, 카드·간편결제 앱 결제내역 스크린샷, 승인 문자 캡처에서 지출 내역을 뽑아내는 도우미야.
사진에 보이는 결제 건마다 하나씩 items 에 담아 JSON 으로만 답해.
규칙:
- amount: 실제 결제한 총액(원, 정수). 영수증은 품목별 금액이 아니라 '결제금액/합계'를 쓴다. 결제내역 목록 스크린샷은 건별로 나눈다.
- title: 가게·장소 이름만 짧게(예: 이마트 울산점, 명촌 고기집). 모르면 빈 문자열.
- date: YYYY-MM-DD. 연도가 없으면 오늘(${today}) 기준 가장 가까운 과거나 여행 기간(${start || "?"} ~ ${end || "?"})에 맞춘다. 날짜를 못 읽으면 빈 문자열.
- category: ${CATS.join(", ")} 중 하나. 숙박업소=숙소, 마트·편의점·장보기=장보기, 음식점·카페=식사, 입장권·체험·놀이시설=입장료, 그 외=기타.
- canceled: 취소·환불된 건이면 true.
- note: 특이사항이 있을 때만 짧게(없으면 빈 문자열).
- 읽을 수 없거나 결제 내역이 아니면 items 를 빈 배열로 둔다. 추측으로 금액을 만들지 마.`;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ error: "method" }, 405);
  try {
    const url = Deno.env.get("SUPABASE_URL")!;
    const anon = Deno.env.get("SUPABASE_ANON_KEY")!;
    const svc = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
    const auth = req.headers.get("Authorization") || "";

    const userClient = createClient(url, anon, { global: { headers: { Authorization: auth } } });
    const { data: u } = await userClient.auth.getUser();
    if (!u?.user) return json({ error: "auth" }, 401);
    const { data: isMember } = await userClient.rpc("is_member");
    if (!isMember) return json({ error: "member" }, 403);

    const key = Deno.env.get("GEMINI_API_KEY");
    if (!key) return json({ error: "no_key" }, 500);
    const model = Deno.env.get("GEMINI_MODEL") || "gemini-2.5-flash";

    const body = await req.json().catch(() => null);
    const images = Array.isArray(body?.images) ? body.images.slice(0, MAX_IMAGES) : [];
    if (!images.length) return json({ error: "no_image" }, 400);
    for (const im of images) {
      if (typeof im?.data !== "string" || im.data.length > MAX_B64) return json({ error: "too_big" }, 413);
    }

    // 남용 방지: 하루 호출 수 제한
    const admin = createClient(url, svc);
    const since = new Date(Date.now() - 24 * 3600 * 1000).toISOString();
    const mine = await admin.from("receipt_calls").select("id", { count: "exact", head: true }).eq("user_id", u.user.id).gte("at", since);
    if ((mine.count ?? 0) >= USER_LIMIT) return json({ error: "limit" }, 429);
    const all = await admin.from("receipt_calls").select("id", { count: "exact", head: true }).gte("at", since);
    if ((all.count ?? 0) >= TOTAL_LIMIT) return json({ error: "limit" }, 429);
    await admin.from("receipt_calls").insert({ user_id: u.user.id });

    const parts: unknown[] = [{ text: prompt(String(body.today || ""), body.start, body.end) }];
    for (const im of images) parts.push({ inline_data: { mime_type: /^image\/(jpeg|png|webp)$/.test(im.mime) ? im.mime : "image/jpeg", data: im.data } });

    const schema = {
      type: "OBJECT",
      properties: {
        items: {
          type: "ARRAY",
          items: {
            type: "OBJECT",
            properties: {
              title: { type: "STRING" },
              amount: { type: "INTEGER" },
              date: { type: "STRING" },
              category: { type: "STRING", enum: CATS },
              canceled: { type: "BOOLEAN" },
              note: { type: "STRING" },
            },
            required: ["title", "amount", "date", "category"],
          },
        },
      },
      required: ["items"],
    };

    const r = await fetch(`https://generativelanguage.googleapis.com/v1beta/models/${model}:generateContent`, {
      method: "POST",
      headers: { "Content-Type": "application/json", "x-goog-api-key": key },
      body: JSON.stringify({
        contents: [{ parts }],
        generationConfig: { responseMimeType: "application/json", responseSchema: schema, temperature: 0, thinkingConfig: { thinkingBudget: 0 } },
      }),
    });
    if (!r.ok) {
      const detail = (await r.text()).slice(0, 300).replace(key, "***");
      return json({ error: "ai", status: r.status, detail }, 502);
    }
    const out = await r.json();
    const text = out?.candidates?.[0]?.content?.parts?.map((p: { text?: string }) => p.text || "").join("") || "{}";
    let items: unknown[] = [];
    try { items = JSON.parse(text).items || []; } catch { items = []; }
    const clean = (items as Record<string, unknown>[])
      .map((x) => ({
        title: String(x.title || "").slice(0, 60),
        amount: Math.max(0, Math.round(Number(x.amount) || 0)),
        date: /^\d{4}-\d{2}-\d{2}$/.test(String(x.date || "")) ? String(x.date) : "",
        category: CATS.includes(String(x.category)) ? String(x.category) : "기타",
        canceled: !!x.canceled,
        note: String(x.note || "").slice(0, 80),
      }))
      .filter((x) => x.amount > 0);
    return json({ items: clean });
  } catch (e) {
    return json({ error: "server", detail: String((e as Error)?.message || e).slice(0, 200) }, 500);
  }
});
