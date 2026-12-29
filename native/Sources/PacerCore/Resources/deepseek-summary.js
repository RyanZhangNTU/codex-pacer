const stored = (key) => {
  const raw = localStorage.getItem(key);
  if (raw == null) return null;
  try { const value = JSON.parse(raw); return value && typeof value === 'object' && 'value' in value ? value.value : value; }
  catch (error) { return raw; }
};
const token = stored('userToken');
if (typeof token !== 'string' || token.length < 8) return { state: 'signedOut' };
let response;
try {
  response = await fetch('/api/v0/users/get_user_summary', { credentials: 'include', cache: 'no-store',
    headers: { 'Authorization': 'Bearer ' + token, 'x-client-platform': 'web', 'x-client-version': '1.0.0' } });
} catch (error) { return { state: 'offline' }; }
if (response.headers.get('x-amzn-waf-action')) return { state: 'challenge' };
if (response.status === 401) return { state: 'signedOut' };
let body;
try { body = await response.json(); } catch (error) { return { state: 'invalid' }; }
const code = body && (body.code || (body.data && body.data.biz_code));
if (code === 40002 || code === 40003) return { state: 'signedOut' };
const data = body && body.data && body.data.biz_data;
if (!data) return { state: 'invalid' };
if (stored('userToken') !== token) return { state: 'invalid' };
let sessionFingerprint;
try {
  const digest = new Uint8Array(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(token)));
  sessionFingerprint = Array.from(digest, (byte) => byte.toString(16).padStart(2, '0')).join('');
} catch (error) { return { state: 'invalid' }; }
if (stored('userToken') !== token) return { state: 'invalid' };
const wallets = (list) => (Array.isArray(list) ? list : []);
const amounts = (list, currency) => wallets(list).filter((w) => w && w.currency === currency).map((w) => String(w.balance));
const other = wallets(data.normal_wallets).concat(wallets(data.bonus_wallets)).some((w) => w && w.currency && !['CNY', 'USD'].includes(w.currency));
const alerts = stored('__appKit_userInfo')?.balanceAlert;
const bound = (alert) => alert?.alertBound != null ? String(alert.alertBound) : null;
return { state: 'ok', sessionFingerprint, otherCurrency: other,
  normal: amounts(data.normal_wallets, 'CNY'), bonus: amounts(data.bonus_wallets, 'CNY'),
  normalUSD: amounts(data.normal_wallets, 'USD'), bonusUSD: amounts(data.bonus_wallets, 'USD'),
  estimation: data.total_available_token_estimation == null ? null : String(data.total_available_token_estimation),
  alertEnabled: !!alerts?.CNY?.enabled, alertBound: bound(alerts?.CNY),
  alertEnabledUSD: !!alerts?.USD?.enabled, alertBoundUSD: bound(alerts?.USD) };
