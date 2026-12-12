# Homeo Guru (Prescription Software) — லைசென்ஸ் அமைப்பு (Super Admin → Reseller → Admin → Customer)

## அமைப்பு எப்படி வேலை செய்கிறது

| நிலை | என்ன செய்யலாம் |
|---|---|
| **Super Admin** (நீங்கள் மட்டும்) | மாஸ்டர் கீ உருவாக்கல் — 1 வருடம் (365 நாள்), 1 மாதம் (30 நாள்), டெமோ (1–7 நாள்). Reseller-களை உருவாக்கி அவர்களுக்கு கீ கொடுத்தல். எல்லா கீ-களையும் பார்த்தல், ரத்து செய்தல். |
| **Reseller** | உங்களிடமிருந்து வாங்கிய கீ-களை வைத்து பல Admin-களை உருவாக்கி அவர்களுக்கு கீ கொடுத்தல். Reseller-ஆல் கீ உருவாக்க முடியாது. |
| **Admin** | Reseller-இடமிருந்து வாங்கிய கீ-களை வைத்து கஸ்டமர்களை (மருத்துவமனை / பிராண்ட் பெயருடன்) உருவாக்கி, ஒவ்வொருவருக்கும் serial key ஒதுக்குதல். |
| **Customer** (மருத்துவர்) | Username + password + serial key போட்டுதான் ஆப்புக்குள் போக முடியும். ஆப்பின் தலைப்பில் அவர்களின் மருத்துவமனைப் பெயர் வரும். |

- கீ கணக்கு "கையிருப்பு" மாதிரி: மேலிருந்து கீழே மட்டும் போகும். பணம் வாங்கியபின் "கீ கொடு" அழுத்துங்கள்; பணப் பரிவர்த்தனை இந்த அமைப்புக்கு வெளியே.
- கஸ்டமர் முதல் முறை உள்நுழையும்போதுதான் கீ-யின் நாட்கள் தொடங்கும்.
- புதுப்பித்தல் (renewal): Admin புதிய கீ ஒதுக்கினால், பழைய கீ முடிந்த நாளிலிருந்து புதிய நாட்கள் சேரும். பழையது முடிந்ததும் புதியது தானாகத் தொடங்கும்.
- ஒவ்வொருவரும் தனக்குக் கீழ் உள்ளவர்களை மட்டுமே பார்க்க முடியும். ஒரு Reseller இன்னொரு Reseller-இன் Admin-களையோ கஸ்டமர்களையோ பார்க்க முடியாது.
- "தடு" — அந்த நபரின் உள்நுழைவு மட்டும் நிற்கும். "திரும்பப் பெறு" — பயன்படுத்தாத கீ-களை உங்களிடம் திரும்ப எடுக்கலாம்.

## கோப்புகள்

```
index.html                         தொடக்கப் பக்கம் (மருத்துவர் உள்நுழைவு மட்டும்)
app/index.html                     மருத்துவர் ஆப் (login gate உடன்)
controlpanel/index.html            Super Admin / Reseller / Admin பலகை
config.js                          Supabase விவரம் — இதை மட்டும் நிரப்புங்கள்
supabase/schema.sql                டேட்டாபேஸ் அமைப்பு
supabase/functions/homeo-manage-user/  லாகின் உருவாக்கும் server function
```

## நிறுவுதல் (ஒருமுறை மட்டும்)

Homeo Guru தன் டேட்டா முழுவதையும் **`homeo`** என்ற தனி schema-வில் வைக்கிறது. அதனால் Landing Page Studio இருக்கும் அதே Supabase project-லேயே நிறுவலாம்; அதன் `public` டேபிள்களை (pages, license_keys…) இது தொடாது.

### 1. டேட்டாபேஸ்
**SQL Editor → New query** → `supabase/schema.sql` முழுவதையும் paste செய்து **Run**. "Success. No rows returned" என்று வர வேண்டும்.

### 2. `homeo` schema-வை API-க்குத் திறத்தல்
**Project Settings → Data API** (அல்லது **API**) → **Exposed schemas** → ஏற்கனவே உள்ள `public` உடன் **`homeo`**-ஐயும் சேர்த்து **Save**. (`public`-ஐ நீக்காதீர்கள் — Landing Page Studio-க்கு அது தேவை.)

### 3. Server function
**Edge Functions → Deploy a new function → Via Editor** → பெயர்: **`homeo-manage-user`** → `supabase/functions/homeo-manage-user/index.ts` உள்ளடக்கத்தை paste செய்து **Deploy**. ("Verify JWT" ON-ஆகவே இருக்கட்டும்.)

### 4. Super Admin கணக்கு (நீங்கள்)
Super Admin உங்கள் சொந்த email-லேயே இருக்கலாம் (கட்டுப்பாட்டுப் பலகையில் email போட்டே உள்நுழையலாம்).
1. **Authentication → Users → Add user → Create new user** — உங்கள் email, password, **Auto Confirm User: ON**. (ஏற்கனவே இருந்தால் இந்த ஸ்டெப் தேவையில்லை.)
2. **SQL Editor**-ல் (email-ஐ உங்களுடையதாக மாற்றி) Run செய்யுங்கள்:
```sql
insert into homeo.profiles (id, role, username, full_name)
select id, 'super_admin', 'superadmin', 'Balaji'
from auth.users where email = 'salemvigneshhospital@gmail.com';
```
Reseller, Admin, Customer கணக்குகள் பலகையிலிருந்து username மூலம் உருவாகும்; அவர்கள் username போட்டே உள்நுழைவார்கள்.

### 5. config.js
**Project Settings → API Keys → Legacy API keys**-லிருந்து:
- `supabaseUrl` = Project URL
- `supabaseAnonKey` = `anon` `public` key (service_role key-ஐ **ஒருபோதும்** இங்கே போடக் கூடாது)
- `appUrl` = Vercel-ல் deploy செய்தபின் வரும் முகவரி + `/app/`

### 6. Vercel
இந்த folder-ஐ GitHub repo-வாக push செய்து Vercel-ல் **Import** செய்யுங்கள் (Framework: Other, build command இல்லை). அல்லது folder-க்குள் `npx vercel --prod`.
Deploy ஆனதும் `appUrl`-ஐ config.js-ல் சரிசெய்து மீண்டும் deploy செய்யுங்கள்.

### Signup பற்றி
"Allow new users to sign up"-ஐ Landing Page Studio பயன்படுத்தினால் ON-ஆகவே விடலாம். யாராவது தாங்களே sign up செய்தாலும், `homeo.profiles`-ல் பதிவு இல்லாததால் Homeo Guru-வில் எதையும் பார்க்கவோ செய்யவோ முடியாது.

## தினசரிப் பயன்பாடு

1. **நீங்கள் (Super Admin):** `https://உங்கள்-site/controlpanel/` → `superadmin` ஆக உள்நுழைவு → "மாஸ்டர் கீ உருவாக்கு" → "+ புதிய Reseller" → அந்த Reseller வரிசையில் "கீ கொடு".
2. **Reseller:** அதே `/controlpanel/`-ல் தன் username-ல் உள்நுழைவு → "+ புதிய Admin" → "கீ கொடு".
3. **Admin:** `/controlpanel/` → "+ புதிய Customer" (மருத்துவமனைப் பெயர், டாக்டர், username, password, மொபைல், ஊர்) → "கீ ஒதுக்கு" → வரும் செய்தியை WhatsApp-ல் அனுப்பலாம்.
4. **மருத்துவர்:** `https://உங்கள்-site/app/` → username, password, serial key → ஆப் திறக்கும்; மேலே மருத்துவமனைப் பெயரும், "X நாள் மீதம்" என்றும் தெரியும்.

## கவனிக்க வேண்டியவை
- Username: 3–30 எழுத்து, a–z, 0–9, `.` `_` `-` மட்டும். Password குறைந்தது 6 எழுத்து.
- மறந்த password: அவருக்கு மேலே உள்ளவர் பலகையில் "Password" பட்டன் மூலம் மாற்றலாம்.
- ஆப்பின் மருந்துத் தகவல்கள் பக்கத்துக்குள்ளேயே இருக்கின்றன. Login இல்லாமல் ஆப் திறக்காது; ஆனால் தொழில்நுட்பம் தெரிந்த ஒருவர் பக்கத்தின் code-ஐ நகலெடுப்பதைத் தடுக்க, மருந்துத் தகவல்களையும் Supabase-க்கு மாற்ற வேண்டும். தேவைப்பட்டால் அடுத்த கட்டமாகச் செய்யலாம்.
- இணைய இணைப்பு இல்லாதபோது, கடைசியாகச் சரிபார்த்த லைசென்ஸ் முடியும் வரை ஆப் திறக்கும்.
