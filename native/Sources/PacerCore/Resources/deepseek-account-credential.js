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
const alert = stored('__appKit_userInfo')?.balanceAlert?.CNY;
return { token, alertBound: alert?.enabled && alert.alertBound != null ? String(alert.alertBound) : null };
