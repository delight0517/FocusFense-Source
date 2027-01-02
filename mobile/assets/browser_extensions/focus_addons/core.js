// 기능 목록과 계산. 화면을 건드리지 않습니다.
var FFA = {
  list: [
    ['pull', '끌림 알아채기(실험)', '행동 신호를 모으고 하루 6번까지 ‘붙들려 있었나요?’ 묻기. Alt+P는 ‘방금 끌렸어’'],
    ['pullImage', '끌림 알아채기(실험)', '썸네일 자극 점수를 기기 안 AI로 계산(점수만 저장)'],
    ['pullVeil', '끌림 알아채기(실험)', '내 답으로 배운 그림 모델이 통과하면, 붙들릴 것 같은 썸네일만 미리 옅게(올리면 보임)'],
    ['pullPractice', '끌림 알아채기(실험)', '답이 모이기 전에도 45초 머물면 멈춤 창 미리 써 보기'],
    ['smartAsk', '끌림 알아채기(실험)', '덜 묻기: 하루 4번까지, 절반은 아무 때나, 절반은 모델이 헷갈리는 순간에'],
    ['pauseCompare', '끌림 알아채기(실험)', '멈춤 창 방식(질문·10초 숨·바로 닫기)을 섞어 나에게 듣는 것 비교'],
    ['veilStrong', '끌림 알아채기(실험)', '자극 점수가 높은 썸네일은 처음부터 흐리게(올려도 안 보임)'],
    ['calmTitles', '화면 정리', '제목의 !!! ??? 이모지와 대문자 낚시를 차분하게'],
    ['grayThumbs', '화면 정리', '썸네일을 흑백으로'],
    ['blurThumbs', '화면 정리', '마우스를 올리기 전까지 썸네일 흐리게'],
    ['hideCounts', '화면 정리', '조회수·좋아요 숫자 숨기기'],
    ['quietBadge', '화면 정리', '탭 제목의 알림 숫자 지우기'],
    ['volumeCap', '화면 정리', '영상 소리를 60%까지만'],
    ['fadeColor', '밤', '밤 12시부터 색을 천천히 옅게'],
    ['slowScroll', '밤', '밤 12시부터 스크롤을 살짝 느리게'],
    ['nightNote', '밤', '새벽 1~5시에 "아침에 다시 보면 다를 수 있어요" 한 줄'],
    ['sleepLeft', '밤', '새벽에 "지금 끄면 몇 시간 잘 수 있어요" 표시'],
    ['nightAudio', '밤', '새벽에는 영상 화면을 어둡게(소리는 그대로)'],
    ['riskHours', '밤', '내가 정한 위험 시간대에 화면 흑백'],
    ['askWhy', '들어올 때', '쇼츠·릴스를 열기 전에 이유 한 줄'],
    ['mood', '들어올 때', '지금 기분 고르고 2분 대신 할 일 받기'],
    ['wait90', '들어올 때', '홈 화면 전에 90초 기다리기'],
    ['selfNote', '들어올 때', '내가 나에게 써 둔 말 보여주기'],
    ['homeConfirm', '들어올 때', '홈 화면을 보려면 버튼 한 번 더'],
    ['shortsBreak', '보는 중', '쇼츠 3개마다 한 번 멈추기'],
    ['idleDim', '보는 중', '10분 동안 조작이 없으면 화면 어둡게'],
    ['idleAsk', '보는 중', '10분 동안 조작이 없으면 한 문장 묻기'],
    ['stopHint', '보는 중', '30분 넘으면 "지금 멈춰도 괜찮아요"'],
    ['mission', '보는 중', '20분마다 내 작업 2분 해 보기 제안'],
    ['rotateBreak', '보는 중', '20분마다 멈춤 방식을 바꿔 가며'],
    ['memoUnlock', '보는 중', '하루 허용 시간이 지나면 세 줄 적고 10분 더'],
    ['taper', '보는 중', '하루 허용 시간을 매일 3분씩 줄이기'],
    ['curiosity', '남기기', 'Alt+S: 지금 영상을 나중에 보기 상자에'],
    ['learned', '남기기', 'Alt+L: 배운 점 한 줄 남기기'],
    ['ideaDump', '남기기', 'Alt+I: 떠오른 생각 적고 내일로'],
    ['lectureAction', '남기기', '다음 강의를 보기 전에 해 볼 것 하나 적기'],
    ['inOut', '기록', '오늘 본 시간과 내가 남긴 글 수 보기'],
    ['week', '기록', '최근 7일 본 시간 보기'],
    ['weekSwap', '기록', '한 주는 켜고 한 주는 꺼서 정말 줄었는지 비교(4주 이상, 끈 주에는 줄이는 기능이 쉼)'],
    ['offToday', '기록', '시험·여행일: 오늘 하루 모두 끄기'],
  ],
  calm: (t) => {
    let s = t.replace(/[\p{Extended_Pictographic}\uFE0F]/gu, '').replace(/([!?！？])[!?！？\s]*(?=[!?！？])/g, '').replace(/[!！]+/g, '').replace(/\s{2,}/g, ' ').trim();
    return s.replace(/\b[A-Z]{4,}\b/g, (w) => w[0] + w.slice(1).toLowerCase()) || t;
  },
  // 할 일 한 줄: "9-18 보고서 https://…" (시간대와 주소는 없어도 됨)
  todoFor: (text, hour) => {
    const items = String(text || '').split('\n').map((line) => {
      const m = line.trim().match(/^(?:(\d{1,2})\s*-\s*(\d{1,2})\s+)?(.*?)\s*(https?:\/\/\S+)?$/);
      return m && { from: m[1], to: m[2], name: m[3], url: m[4] || '' };
    }).filter((t) => t && (t.name || t.url));
    const timed = items.find((t) => t.from !== undefined && FFA.inRange(hour, +t.from, +t.to));
    return timed || items.find((t) => t.from === undefined) || null;
  },
  // 번갈아 비교: 시작한 주는 켬, 다음 주는 끔
  offWeek: (start, today) => Math.floor(Math.round((new Date(today) - new Date(start)) / 864e5) / 7) % 2 === 1,
  // 날짜별 { sec, off } 기록에서 켠 주·끈 주의 하루 평균(분)
  swapSummary: (days) => {
    const avg = (off) => { const a = Object.values(days || {}).filter((d) => !!d.off === off); return { days: a.length, min: a.length ? Math.round(a.reduce((s, d) => s + d.sec, 0) / a.length / 60) : 0 }; };
    return { on: avg(false), off: avg(true) };
  },
  day: (d) => `${d.getFullYear()}-${d.getMonth() + 1}-${d.getDate()}`,
  night: (d) => d.getHours() < 5,
  inRange: (h, from, to) => (from === to ? false : from < to ? h >= from && h < to : h >= from || h < to),
  sleepHours: (d, wake) => { let m = wake * 60 - (d.getHours() * 60 + d.getMinutes()); if (m < 0) m += 1440; return Math.round(m / 6) / 10; },
  allowance: (base, startDay, today) => Math.max(15, base - 3 * Math.max(0, Math.round((new Date(today) - new Date(startDay)) / 864e5))),
};
if (typeof module !== 'undefined') module.exports = FFA;
