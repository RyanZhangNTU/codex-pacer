if (new URL(document.baseURI).origin !== 'https://platform.deepseek.com') return null;
const stored = key => {
    const raw = localStorage.getItem(key);
    try {
        const parsed = JSON.parse(raw);
        return parsed && typeof parsed === 'object' && 'value' in parsed ? parsed.value : parsed;
    } catch { return raw; }
};
const token = stored('userToken');
if (typeof token !== 'string' || token.length < 8 || token.length > 16384) return null;
const alerts = stored('__appKit_userInfo')?.balanceAlert;
const bound = (alert) => alert?.enabled && alert.alertBound != null ? String(alert.alertBound) : null;
return { token, alertBound: bound(alerts?.CNY), alertBoundUSD: bound(alerts?.USD) };
