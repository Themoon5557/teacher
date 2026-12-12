-- =====================================================================
-- منصة «تحديات المعلم الملهم» — مخطط قاعدة البيانات الكامل (Supabase / PostgreSQL)
-- نسخة مأخوذة من قاعدة البيانات الحية بتاريخ 2026-12-12
-- طريقة الاستخدام: أنشئ مشروع Supabase جديداً، ثم افتح SQL Editor والصق هذا الملف كاملاً وشغّله.
-- لا يحتوي هذا الملف على أي بيانات (لا معلمين ولا نتائج)، بل البنية والدوال فقط.
-- =====================================================================

set check_function_bodies = off;
create extension if not exists pgcrypto with schema extensions;

-- ---------------------------------------------------------------- الجداول
create table if not exists users (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  login text not null unique,
  pass_hash text not null,
  role text not null default 'teacher' check (role in ('teacher','admin')),
  stage text not null default '',
  subject text not null default '',
  active boolean not null default true,
  created_at timestamptz not null default now(),
  last_login timestamptz,
  must_change boolean not null default false,
  dept text
);

create table if not exists sessions (
  token uuid primary key default gen_random_uuid(),
  user_id uuid not null references users(id) on delete cascade,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null default (now() + interval '30 days')
);
create index if not exists sessions_user_idx on sessions(user_id);

create table if not exists auth_fails (
  login text primary key,
  count integer not null default 0,
  last_at timestamptz not null default now()
);

create table if not exists competitions (
  id serial primary key,
  title text not null,
  description text not null default '',
  stage_target text not null default 'الكل',
  time_limit integer not null default 60 check (time_limit between 5 and 900),
  max_questions integer not null default 20 check (max_questions between 1 and 100),
  status text not null default 'draft' check (status in ('draft','open','closed')),
  starts_at timestamptz,
  ends_at timestamptz,
  created_at timestamptz not null default now(),
  kind text not null default 'mcq' constraint competitions_kind_chk check (kind in ('mcq','tf','scramble','memory','guess','order'))
);

create table if not exists questions (
  id serial primary key,
  competition_id integer not null references competitions(id) on delete cascade,
  body text not null check (length(trim(body)) > 0),
  options text[] not null check (array_length(options,1) between 1 and 8),
  correct smallint not null check (correct between 0 and 3),
  sort integer not null default 0,
  active boolean not null default true,
  created_at timestamptz not null default now(),
  source_user uuid,
  fact_id integer,
  explain text
);
create index if not exists questions_comp_idx on questions(competition_id);

create table if not exists attempts (
  id uuid primary key default gen_random_uuid(),
  competition_id integer not null references competitions(id) on delete cascade,
  user_id uuid not null references users(id) on delete cascade,
  q_order int[] not null,
  current_idx integer not null default 0,
  served_at timestamptz,
  status text not null default 'in_progress' check (status in ('in_progress','done','preview')),
  score integer not null default 0,
  total_ms integer not null default 0,
  started_at timestamptz not null default now(),
  finished_at timestamptz,
  board jsonb,
  mem_open integer,
  moves integer not null default 0,
  preview boolean not null default false,
  unique (competition_id, user_id)
);
create index if not exists attempts_user_idx on attempts(user_id);

create table if not exists answers (
  attempt_id uuid not null references attempts(id) on delete cascade,
  question_id integer not null references questions(id) on delete cascade,
  choice smallint,
  is_correct boolean not null,
  ms integer not null,
  answered_at timestamptz not null default now(),
  override boolean,
  text_answer text,
  primary key (attempt_id, question_id)
);
create index if not exists answers_q_idx on answers(question_id);

create table if not exists answer_overrides (
  id serial primary key,
  attempt_id uuid references attempts(id) on delete cascade,
  question_id integer references questions(id) on delete cascade,
  old_correct boolean,
  new_correct boolean,
  admin_id uuid references users(id) on delete set null,
  created_at timestamptz not null default now()
);

create table if not exists attempt_resets (
  id serial primary key,
  competition_id integer references competitions(id) on delete cascade,
  user_id uuid references users(id) on delete cascade,
  old_score integer, old_total integer, old_total_ms integer, old_status text,
  reset_by uuid references users(id) on delete set null,
  reset_at timestamptz not null default now()
);

create table if not exists password_requests (
  id serial primary key,
  login text not null,
  name text not null,
  user_id uuid references users(id) on delete cascade,
  status text not null default 'pending' check (status in ('pending','auto','done','dismissed')),
  created_at timestamptz not null default now(),
  handled_at timestamptz,
  handled_by uuid references users(id) on delete set null
);
create index if not exists password_requests_status_idx on password_requests(status);

create table if not exists fun_facts (
  id serial primary key,
  user_id uuid not null references users(id) on delete cascade,
  fact text not null check (length(trim(fact)) between 8 and 200),
  status text not null default 'pending' check (status in ('pending','approved','rejected')),
  created_at timestamptz not null default now()
);

create table if not exists feedback (
  id serial primary key,
  user_id uuid not null references users(id) on delete cascade,
  kind text not null check (kind in ('idea','note')),
  body text not null check (length(trim(body)) between 5 and 600),
  status text not null default 'new' check (status in ('new','read')),
  reply text,
  created_at timestamptz not null default now(),
  replied_at timestamptz
);

-- ---------------------------------------------------------------- الدوال (64 دالة)
CREATE OR REPLACE FUNCTION public._admin(p_token uuid)
 RETURNS users
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select * from _user(p_token) where role = 'admin';
$function$
;

CREATE OR REPLACE FUNCTION public._available(c competitions)
 RETURNS boolean
 LANGUAGE sql
 STABLE
AS $function$
  select c.status = 'open' and (c.starts_at is null or now() >= c.starts_at) and (c.ends_at is null or now() <= c.ends_at);
$function$
;

CREATE OR REPLACE FUNCTION public._dept_board(p_stage text, p_comp integer)
 RETURNS json
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  with t as (select id, coalesce(nullif(dept,''),'أخرى') d from users where role = 'teacher' and active and _peer(p_stage, stage)),
  a as (select at.user_id, at.score * 100.0 / nullif(array_length(at.q_order,1),0) p
        from attempts at join competitions c on c.id = at.competition_id
        where at.status = 'done' and c.status <> 'draft' and (p_comp is null or c.id = p_comp)),
  g as (select t.d, count(distinct t.id) teachers, count(distinct a.user_id) parts, count(a.user_id) done, round(avg(a.p)) avg_pct
        from t left join a on a.user_id = t.id group by t.d)
  select coalesce(json_agg(x order by x.points desc, x.avg_pct desc, x.dept), '[]') from (
    select d as dept, teachers, parts, done, coalesce(avg_pct,0) avg_pct, round(parts * 100.0 / teachers) part_pct,
      round(coalesce(avg_pct,0) * 0.7 + parts * 100.0 / teachers * 0.3, 1) points from g) x;
$function$
;

CREATE OR REPLACE FUNCTION public._dept_guess(p text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
AS $function$
  select case
    when s ~ '(بدني|رياضة|لياق)' then 'التربية البدنية'
    when s ~ 'رياضي' then 'الرياضيات'
    when s ~ '(علوم|فيزيا|كيميا|احيا|بيئ|جيولوج)' then 'العلوم'
    when s ~ '(انجليز|انكليز|english)' then 'اللغة الإنجليزية'
    when s ~ '(عربي|لغتي|نحو|ادب|بلاغ)' then 'اللغة العربية'
    when s ~ '(اسلام|دين|شرع|قران|تجويد|فقه|توحيد|حديث|تفسير)' then 'الدراسات الإسلامية'
    when s ~ '(اجتماع|تاريخ|جغراف|وطني|مواطن)' then 'الدراسات الاجتماعية'
    when s ~ '(حاسب|حاسوب|تقني|رقمي|برمج|كمبيوتر|ذكاء)' then 'التقنية الرقمية'
    when s ~ '(فني|فنون|رسم)' then 'التربية الفنية'
    when s ~ '(اداري|اداره|ارشاد|موجه|وكيل|مدير|نشاط)' then 'الإدارة والإرشاد'
    else 'أخرى' end
  from (select lower(translate(coalesce(p,''), 'أإآةى', 'اااهي')) s) x;
$function$
;

CREATE OR REPLACE FUNCTION public._depts()
 RETURNS text[]
 LANGUAGE sql
 IMMUTABLE
AS $function$
  select array['الدراسات الإسلامية','اللغة العربية','الرياضيات','العلوم','اللغة الإنجليزية','الدراسات الاجتماعية','التقنية الرقمية','التربية البدنية','التربية الفنية','الإدارة والإرشاد','أخرى'];
$function$
;

CREATE OR REPLACE FUNCTION public._mem_face(p_attempt attempts, p_pos integer)
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select case when (p_attempt.board -> p_pos ->> 1)::int = 0 then q.body else q.options[1] end
  from questions q where q.id = (p_attempt.board -> p_pos ->> 0)::int;
$function$
;

CREATE OR REPLACE FUNCTION public._norm_login(p text)
 RETURNS text
 LANGUAGE plpgsql
 IMMUTABLE
 SET search_path TO 'public'
AS $function$
declare d text := translate(coalesce(p,''), '٠١٢٣٤٥٦٧٨٩', '0123456789');
begin
  if d ~ '^[\s\d\+\-\(\)]+$' then
    d := regexp_replace(d, '\D', '', 'g');
    if d like '00966%' then d := '0' || substr(d, 6);
    elsif d like '966%' then d := '0' || substr(d, 4);
    elsif d like '5%' and length(d) = 9 then d := '0' || d;
    end if;
    return d;
  end if;
  return lower(trim(d));
end $function$
;

CREATE OR REPLACE FUNCTION public._norm_name(p text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
AS $function$
  select lower(regexp_replace(translate(trim(coalesce(p,'')), 'أإآةى', 'اااهي'), '\s+', ' ', 'g'));
$function$
;

CREATE OR REPLACE FUNCTION public._norm_word(p text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
AS $function$
  select translate(regexp_replace(coalesce(p,''), '[\sـً-ٰٟ]', '', 'g'), 'أإآٱىة', 'اااايه');
$function$
;

CREATE OR REPLACE FUNCTION public._peer(p_viewer text, p_other text)
 RETURNS boolean
 LANGUAGE sql
 IMMUTABLE
AS $function$
  select coalesce(p_viewer,'') in ('','المتوسطة والثانوية','الكل') or p_other = p_viewer or p_other = 'المتوسطة والثانوية';
$function$
;

CREATE OR REPLACE FUNCTION public._preview_status()
 RETURNS trigger
 LANGUAGE plpgsql
AS $function$
begin
  if new.preview and new.status = 'done' then new.status := 'preview'; end if;
  return new;
end $function$
;

CREATE OR REPLACE FUNCTION public._rank(p_attempt uuid)
 RETURNS integer
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select r::int from (select id, rank() over (order by score desc, finished_at asc) r
    from attempts where status = 'done' and competition_id = (select competition_id from attempts where id = p_attempt)) x
  where id = p_attempt;
$function$
;

CREATE OR REPLACE FUNCTION public._recalc_attempt(p_attempt uuid)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  update attempts set score = (select count(*) from answers where attempt_id = p_attempt and is_correct) where id = p_attempt;
$function$
;

CREATE OR REPLACE FUNCTION public._shuffle_diff(p text[])
 RETURNS text[]
 LANGUAGE sql
AS $function$
  with r as (select array_agg(s order by random()) a from unnest(p) s)
  select case when a = p then (select array_agg(e order by i desc) from unnest(a) with ordinality t(e, i)) else a end from r;
$function$
;

CREATE OR REPLACE FUNCTION public._srank(p_attempt uuid, p_stage text)
 RETURNS integer
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select r::int from (select a.id, rank() over (order by a.score desc, a.finished_at asc) r
    from attempts a join users us on us.id = a.user_id
    where a.status = 'done' and a.competition_id = (select competition_id from attempts where id = p_attempt)
      and (_peer(p_stage, us.stage) or a.id = p_attempt)) x
  where id = p_attempt;
$function$
;

CREATE OR REPLACE FUNCTION public._user(p_token uuid)
 RETURNS users
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select u.* from sessions s join users u on u.id = s.user_id
  where s.token = p_token and s.expires_at > now() and u.active;
$function$
;

CREATE OR REPLACE FUNCTION public._user_json(u users)
 RETURNS json
 LANGUAGE sql
 IMMUTABLE
AS $function$
  select json_build_object('id', u.id, 'name', u.name, 'login', u.login, 'role', u.role, 'stage', u.stage, 'subject', u.subject,
    'dept', u.dept, 'created_at', u.created_at, 'must_change', u.must_change);
$function$
;

CREATE OR REPLACE FUNCTION public._visible(c competitions, u users)
 RETURNS boolean
 LANGUAGE sql
 STABLE
AS $function$
  select c.status <> 'draft' and (c.stage_target = 'الكل' or u.stage = c.stage_target or u.stage = 'المتوسطة والثانوية' or u.role = 'admin');
$function$
;

CREATE OR REPLACE FUNCTION public.admin_all_results(p_token uuid)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  if (_admin(p_token)).id is null then return json_build_object('error','auth'); end if;
  return (select coalesce(json_agg(x), '[]') from (
    select c.title, us.name, us.login as phone, us.stage, us.subject, a.status, a.score, array_length(a.q_order,1) total, a.total_ms,
      case when a.status = 'done' then _rank(a.id) end as rank, a.started_at, a.finished_at
    from attempts a join users us on us.id = a.user_id join competitions c on c.id = a.competition_id
    order by c.id desc, a.score desc, a.finished_at asc nulls last) x);
end $function$
;

CREATE OR REPLACE FUNCTION public.admin_allow_retake(p_token uuid, p_attempt uuid)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare me users := _admin(p_token); a attempts;
begin
  if me.id is null then return json_build_object('error','auth'); end if;
  select * into a from attempts where id = p_attempt;
  if not found then return json_build_object('error','المحاولة غير موجودة'); end if;
  insert into attempt_resets(competition_id, user_id, old_score, old_total, old_total_ms, old_status, reset_by)
  values (a.competition_id, a.user_id, a.score, array_length(a.q_order,1), a.total_ms, a.status, me.id);
  delete from attempts where id = p_attempt;
  return json_build_object('ok', true);
end $function$
;

CREATE OR REPLACE FUNCTION public.admin_comp_top(p_token uuid, p_comp integer, p_stage text)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare st text := coalesce(nullif(p_stage,''),'الكل');
begin
  if (_admin(p_token)).id is null then return json_build_object('error','auth'); end if;
  return json_build_object('comp', p_comp,
    'participants', (select count(*) from attempts a join users us on us.id = a.user_id where a.competition_id = p_comp and a.status = 'done' and _peer(st, us.stage)),
    'rows', (select coalesce(json_agg(x), '[]') from (
      select rank() over (order by a.score desc, a.finished_at asc) rank, us.name, us.stage, us.subject, a.score,
        array_length(a.q_order,1) total, a.total_ms, round(a.score * 100.0 / nullif(array_length(a.q_order,1),0)) pct
      from attempts a join users us on us.id = a.user_id
      where a.competition_id = p_comp and a.status = 'done' and _peer(st, us.stage)
      order by a.score desc, a.finished_at asc limit 10) x));
end $function$
;

CREATE OR REPLACE FUNCTION public.admin_competition(p_token uuid, p_id integer)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare u users := _admin(p_token);
begin
  if u.id is null then return json_build_object('error','auth'); end if;
  return json_build_object(
    'competition', (select row_to_json(c) from competitions c where id = p_id),
    'questions', (select coalesce(json_agg(q order by q.sort, q.id), '[]') from (select id, body, options, correct, sort, active, fact_id, explain from questions where competition_id = p_id) q),
    'attempts', (select coalesce(json_agg(x), '[]') from (
      select a.id, us.name, us.login as phone, us.stage, us.subject, a.status, a.score, array_length(a.q_order,1) total, a.total_ms, a.moves, a.preview,
        a.current_idx, a.started_at, a.finished_at,
        (select count(*) from attempt_resets r where r.competition_id = p_id and r.user_id = a.user_id) as resets,
        (select coalesce(json_agg(json_build_object('q', n.question_id, 'c', n.choice, 'ok', n.is_correct, 'ms', n.ms, 'ov', n.override, 't', n.text_answer) order by n.answered_at), '[]')
          from answers n where n.attempt_id = a.id) answers
      from attempts a join users us on us.id = a.user_id where a.competition_id = p_id
      order by (a.status = 'done') desc, a.score desc, a.finished_at asc nulls last) x));
end $function$
;

CREATE OR REPLACE FUNCTION public.admin_create_user(p_token uuid, p_name text, p_login text, p_password text, p_role text, p_stage text, p_subject text)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
declare l text := _norm_login(p_login); nid uuid;
begin
  if (_admin(p_token)).id is null then return json_build_object('error','auth'); end if;
  if length(trim(coalesce(p_name,''))) < 3 then return json_build_object('error','اكتب الاسم'); end if;
  if length(l) < 3 then return json_build_object('error','اكتب رقم الجوال أو اسم المستخدم'); end if;
  if length(coalesce(p_password,'')) < 6 then return json_build_object('error','كلمة المرور 6 أحرف على الأقل'); end if;
  if p_role not in ('teacher','admin') then return json_build_object('error','صلاحية غير صحيحة'); end if;
  if exists (select 1 from users where login = l) then return json_build_object('error','الحساب موجود مسبقاً'); end if;
  insert into users(name, login, pass_hash, role, stage, subject)
  values (trim(p_name), l, crypt(p_password, gen_salt('bf')), p_role, coalesce(p_stage,''), coalesce(p_subject,'')) returning id into nid;
  return json_build_object('id', nid);
end $function$
;

CREATE OR REPLACE FUNCTION public.admin_delete_attempt(p_token uuid, p_id uuid)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  if (_admin(p_token)).id is null then return json_build_object('error','auth'); end if;
  delete from attempts where id = p_id;
  return json_build_object('deleted', true);
end $function$
;

CREATE OR REPLACE FUNCTION public.admin_delete_competition(p_token uuid, p_id integer)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  if (_admin(p_token)).id is null then return json_build_object('error','auth'); end if;
  delete from competitions where id = p_id;
  return json_build_object('deleted', true);
end $function$
;

CREATE OR REPLACE FUNCTION public.admin_delete_question(p_token uuid, p_id integer)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  if (_admin(p_token)).id is null then return json_build_object('error','auth'); end if;
  if exists (select 1 from answers where question_id = p_id) then
    update questions set active = false where id = p_id;
    return json_build_object('archived', true);
  end if;
  delete from questions where id = p_id;
  return json_build_object('deleted', true);
end $function$
;

CREATE OR REPLACE FUNCTION public.admin_fact_status(p_token uuid, p_id integer, p_status text)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  if (_admin(p_token)).id is null then return json_build_object('error','auth'); end if;
  if p_status not in ('pending','approved','rejected') then return json_build_object('error','حالة غير صحيحة'); end if;
  update fun_facts set status = p_status where id = p_id;
  return json_build_object('ok', true);
end $function$
;

CREATE OR REPLACE FUNCTION public.admin_feedback(p_token uuid)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  if (_admin(p_token)).id is null then return json_build_object('error','auth'); end if;
  return (select coalesce(json_agg(x order by x.status = 'new' desc, x.created_at desc), '[]') from (
    select f.id, f.kind, f.body, f.status, f.reply, f.created_at, f.replied_at, us.name, us.stage, us.subject, us.dept
    from feedback f join users us on us.id = f.user_id order by f.created_at desc limit 300) x);
end $function$
;

CREATE OR REPLACE FUNCTION public.admin_feedback_update(p_token uuid, p_id integer, p_reply text)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare r text := nullif(trim(coalesce(p_reply,'')), '');
begin
  if (_admin(p_token)).id is null then return json_build_object('error','auth'); end if;
  if r is not null and length(r) > 600 then return json_build_object('error','اختصر الرد إلى 600 حرف'); end if;
  update feedback set status = 'read', reply = coalesce(r, reply), replied_at = case when r is not null then now() else replied_at end where id = p_id;
  return json_build_object('ok', true);
end $function$
;

CREATE OR REPLACE FUNCTION public.admin_fun_facts(p_token uuid)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  if (_admin(p_token)).id is null then return json_build_object('error','auth'); end if;
  return (select coalesce(json_agg(x order by x.status = 'pending' desc, x.created_at desc), '[]') from (
    select f.id, f.fact, f.status, f.created_at, us.name, us.stage, us.subject,
      (select count(*) from questions q where q.fact_id = f.id) used
    from fun_facts f join users us on us.id = f.user_id) x);
end $function$
;

CREATE OR REPLACE FUNCTION public.admin_generate_guess(p_token uuid, p_comp integer)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare f record; opts text[]; n int := 0; skipped int := 0;
begin
  if (_admin(p_token)).id is null then return json_build_object('error','auth'); end if;
  if (select kind from competitions where id = p_comp) is distinct from 'guess' then return json_build_object('error','هذه ليست مسابقة «خمّن المعلم»'); end if;
  for f in select ff.*, us.name owner from fun_facts ff join users us on us.id = ff.user_id
           where ff.status = 'approved' and not exists (select 1 from questions q where q.competition_id = p_comp and q.fact_id = ff.id)
           order by ff.created_at loop
    select array_agg(x order by random()) into opts from (
      select f.owner x union all
      (select name from (select distinct name from users where role = 'teacher' and active and id <> f.user_id and name <> f.owner) d order by random() limit 3)) z;
    if coalesce(array_length(opts,1),0) < 4 then skipped := skipped + 1; continue; end if;
    insert into questions(competition_id, body, options, correct, sort, source_user, fact_id)
    values (p_comp, f.fact, opts, array_position(opts, f.owner) - 1,
            (select coalesce(max(sort),0)+1 from questions where competition_id = p_comp), f.user_id, f.id);
    n := n + 1;
  end loop;
  if n = 0 and skipped > 0 then return json_build_object('error','تحتاج 4 معلمين على الأقل لتوليد الخيارات'); end if;
  return json_build_object('added', n);
end $function$
;

CREATE OR REPLACE FUNCTION public.admin_overview(p_token uuid)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare u users := _admin(p_token);
begin
  if u.id is null then return json_build_object('error','auth'); end if;
  return json_build_object(
    'feedback_new', (select count(*) from feedback where status = 'new'), 'kpi', json_build_object(
      'teachers', (select count(*) from users where role = 'teacher'),
      'active_teachers', (select count(distinct user_id) from attempts),
      'competitions', (select count(*) from competitions),
      'open', (select count(*) from competitions c where _available(c)),
      'done', (select count(*) from attempts where status = 'done'),
      'in_progress', (select count(*) from attempts where status = 'in_progress'),
      'questions', (select count(*) from questions),
      'avg_pct', (select round(avg(score * 100.0 / nullif(array_length(q_order,1),0))) from attempts where status = 'done'),
      'avg_ms', (select round(avg(total_ms)) from attempts where status = 'done')),
    'competitions', (select coalesce(json_agg(x order by x.created_at desc), '[]') from (
      select c.id, c.title, c.kind, c.status, c.stage_target, c.created_at, _available(c) as available,
        (select count(*) from questions q where q.competition_id = c.id and q.active) as q_count,
        (select count(*) from attempts a where a.competition_id = c.id) as participants,
        (select count(*) from attempts a where a.competition_id = c.id and a.status = 'done') as done,
        (select round(avg(a.score * 100.0 / nullif(array_length(a.q_order,1),0))) from attempts a where a.competition_id = c.id and a.status = 'done') as avg_pct
      from competitions c) x),
    'stage_dist', (select coalesce(json_agg(x), '[]') from (select stage, count(*) n from users where role = 'teacher' group by stage order by n desc) x),
    'subject_dist', (select coalesce(json_agg(x), '[]') from (select subject, count(*) n from users where role = 'teacher' group by subject order by n desc limit 8) x),
    'score_dist', (select json_build_array(
        count(*) filter (where p < 50), count(*) filter (where p >= 50 and p < 70),
        count(*) filter (where p >= 70 and p < 90), count(*) filter (where p >= 90))
      from (select score * 100.0 / nullif(array_length(q_order,1),0) p from attempts where status = 'done') s),
    'top', (select coalesce(json_agg(x), '[]') from (
      select us.name, us.stage, us.subject, count(*) comps, sum(a.score) correct,
        round(avg(a.score * 100.0 / nullif(array_length(a.q_order,1),0))) avg_pct, sum(a.total_ms) total_ms
      from attempts a join users us on us.id = a.user_id where a.status = 'done'
      group by us.id order by sum(a.score) desc, avg(a.score * 1.0 / nullif(array_length(a.q_order,1),0)) desc, sum(a.total_ms) asc limit 10) x),
    'recent', (select coalesce(json_agg(x), '[]') from (
      select us.name, c.title, a.score, array_length(a.q_order,1) total, a.finished_at
      from attempts a join users us on us.id = a.user_id join competitions c on c.id = a.competition_id
      where a.status = 'done' order by a.finished_at desc limit 8) x),
    'daily', (select coalesce(json_agg(x order by x.d), '[]') from (
      select to_char(d, 'YYYY-MM-DD') d,
        (select count(*) from users where role = 'teacher' and created_at::date = d::date) signups,
        (select count(*) from attempts where status = 'done' and finished_at::date = d::date) done
      from generate_series(current_date - 13, current_date, interval '1 day') d) x));
end $function$
;

CREATE OR REPLACE FUNCTION public.admin_password_requests(p_token uuid)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  if (_admin(p_token)).id is null then return json_build_object('error','auth'); end if;
  return (select coalesce(json_agg(x order by x.created_at desc), '[]') from (
    select r.id, r.status, r.login as phone, r.name as typed_name, us.name as account_name, us.stage, us.subject, r.user_id, r.created_at,
      us.must_change as still_temp
    from password_requests r left join users us on us.id = r.user_id where r.status in ('pending','auto')) x);
end $function$
;

CREATE OR REPLACE FUNCTION public.admin_preview_start(p_token uuid, p_comp integer)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare u users := _admin(p_token); c competitions; a attempts; ord int[]; brd jsonb;
begin
  if u.id is null then return json_build_object('error','auth'); end if;
  select * into c from competitions where id = p_comp;
  if not found then return json_build_object('error','المسابقة غير موجودة'); end if;
  delete from attempts where competition_id = p_comp and user_id = u.id;
  select array_agg(id) into ord from (select id from questions where competition_id = p_comp and active order by random() limit c.max_questions) q;
  if ord is null or (c.kind = 'memory' and array_length(ord,1) < 2) then return json_build_object('error','أضف أسئلة مفعّلة للمسابقة أولاً'); end if;
  if c.kind = 'memory' then
    select jsonb_agg(jsonb_build_array(qid, side) order by random()) into brd from unnest(ord) qid cross join (values (0),(1)) s(side);
  end if;
  insert into attempts(competition_id, user_id, q_order, board, preview) values (p_comp, u.id, ord, brd, true) returning * into a;
  return json_build_object('attempt_id', a.id, 'status', a.status);
end $function$
;

CREATE OR REPLACE FUNCTION public.admin_resolve_password_request(p_token uuid, p_id integer, p_new_password text)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
declare me users := _admin(p_token); r password_requests;
begin
  if me.id is null then return json_build_object('error','auth'); end if;
  select * into r from password_requests where id = p_id;
  if not found then return json_build_object('error','الطلب غير موجود'); end if;
  if p_new_password is not null then
    if length(p_new_password) < 6 then return json_build_object('error','كلمة المرور 6 أحرف على الأقل'); end if;
    update users set pass_hash = crypt(p_new_password, gen_salt('bf')), must_change = true where id = r.user_id;
    delete from sessions where user_id = r.user_id;
    delete from auth_fails where login = r.login;
    update password_requests set status = 'done', handled_at = now(), handled_by = me.id where id = p_id;
  else
    update password_requests set status = case when status = 'auto' then 'done' else 'dismissed' end, handled_at = now(), handled_by = me.id where id = p_id;
  end if;
  return json_build_object('ok', true);
end $function$
;

CREATE OR REPLACE FUNCTION public.admin_save_competition(p_token uuid, p_id integer, p_title text, p_description text, p_stage text, p_time_limit integer, p_max integer, p_status text, p_starts timestamp with time zone, p_ends timestamp with time zone, p_kind text DEFAULT 'mcq'::text)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare u users := _admin(p_token); nid int; k text := coalesce(p_kind,'mcq'); oldk text;
begin
  if u.id is null then return json_build_object('error','auth'); end if;
  if length(trim(coalesce(p_title,''))) = 0 then return json_build_object('error','اكتب عنوان المسابقة'); end if;
  if k not in ('mcq','tf','scramble','memory','guess','order') then return json_build_object('error','اختر نوع المسابقة'); end if;
  if coalesce(p_stage,'') not in ('الكل','المتوسطة','الثانوية') then return json_build_object('error','اختر الفئة المستهدفة'); end if;
  if k = 'memory' then
    if p_time_limit is null or p_time_limit not between 20 and 900 then return json_build_object('error','مدة اللعبة بين 20 و900 ثانية'); end if;
    if p_max is null or p_max not between 2 and 12 then return json_build_object('error','عدد الأزواج في اللوحة بين 2 و12'); end if;
  else
    if p_time_limit is null or p_time_limit not between 5 and 600 then return json_build_object('error','مدة السؤال بين 5 و600 ثانية'); end if;
    if p_max is null or p_max not between 1 and 100 then return json_build_object('error','عدد الأسئلة بين 1 و100'); end if;
  end if;
  if p_status not in ('draft','open','closed') then return json_build_object('error','حالة غير صحيحة'); end if;
  if p_starts is not null and p_ends is not null and p_ends <= p_starts then return json_build_object('error','موعد الانتهاء يجب أن يكون بعد موعد البدء'); end if;
  if p_id is null then
    insert into competitions(title, description, stage_target, time_limit, max_questions, status, starts_at, ends_at, kind)
    values (trim(p_title), coalesce(trim(p_description),''), p_stage, p_time_limit, p_max, p_status, p_starts, p_ends, k) returning id into nid;
  else
    select kind into oldk from competitions where id = p_id;
    if oldk is distinct from k and exists (select 1 from questions where competition_id = p_id) then
      return json_build_object('error','لا يمكن تغيير نوع المسابقة بعد إضافة أسئلة لها');
    end if;
    update competitions set title = trim(p_title), description = coalesce(trim(p_description),''), stage_target = p_stage,
      time_limit = p_time_limit, max_questions = p_max, status = p_status, starts_at = p_starts, ends_at = p_ends, kind = k
    where id = p_id returning id into nid;
  end if;
  return json_build_object('id', nid);
end $function$
;

CREATE OR REPLACE FUNCTION public.admin_save_question(p_token uuid, p_id integer, p_comp integer, p_body text, p_options text[], p_correct integer, p_active boolean)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare nid int; old_correct smallint; n int := 0; a uuid; k text; cid int := p_comp; opts text[] := p_options; cor int := p_correct; w text;
begin
  if (_admin(p_token)).id is null then return json_build_object('error','auth'); end if;
  if p_id is not null then select competition_id into cid from questions where id = p_id; end if;
  select kind into k from competitions where id = cid;
  if k is null then return json_build_object('error','المسابقة غير موجودة'); end if;
  if length(trim(coalesce(p_body,''))) = 0 then
    return json_build_object('error', case k when 'scramble' then 'اكتب التلميح' when 'memory' then 'اكتب نص البطاقة الأولى' when 'tf' then 'اكتب العبارة'
      when 'guess' then 'اكتب المعلومة' when 'order' then 'اكتب عنوان المهمة' else 'اكتب نص السؤال' end);
  end if;
  if k in ('mcq','guess') then
    if coalesce(array_length(opts,1),0) <> 4 or exists (select 1 from unnest(opts) o where length(trim(coalesce(o,''))) = 0) or cor is null or cor not between 0 and 3 then
      return json_build_object('error','أكمل النص والخيارات الأربعة وحدّد الإجابة الصحيحة');
    end if;
  elsif k = 'tf' then
    if cor is null or cor not between 0 and 1 then return json_build_object('error','حدّد هل العبارة صحيحة أم خاطئة'); end if;
    opts := array['صح','خطأ'];
  elsif k = 'scramble' then
    w := trim(coalesce(opts[1],''));
    if length(_norm_word(w)) not between 2 and 14 then return json_build_object('error','الكلمة من حرفين إلى 14 حرفاً'); end if;
    if w ~ '\s' then return json_build_object('error','اكتب كلمة واحدة بلا مسافات'); end if;
    opts := array[w]; cor := 0;
  elsif k = 'order' then
    select array_agg(trim(o) order by i) into opts from unnest(opts) with ordinality t(o, i) where length(trim(coalesce(o,''))) > 0;
    if coalesce(array_length(opts,1),0) not between 3 and 6 then return json_build_object('error','اكتب من 3 إلى 6 خطوات بالترتيب الصحيح'); end if;
    if (select count(distinct o) from unnest(opts) o) <> array_length(opts,1) then return json_build_object('error','لا تكرّر الخطوة نفسها'); end if;
    if exists (select 1 from unnest(opts) o where length(o) > 80) then return json_build_object('error','اختصر كل خطوة إلى 80 حرفاً'); end if;
    cor := 0;
  else
    w := trim(coalesce(opts[1],''));
    if length(w) = 0 then return json_build_object('error','اكتب نص البطاقة المطابقة'); end if;
    if length(trim(p_body)) > 40 or length(w) > 60 then return json_build_object('error','اختصر نص البطاقتين (40 و60 حرفاً كحد أقصى)'); end if;
    opts := array[w]; cor := 0;
  end if;
  if p_id is null then
    insert into questions(competition_id, body, options, correct, active, sort)
    values (cid, trim(p_body), opts, cor, coalesce(p_active,true), (select coalesce(max(sort),0)+1 from questions where competition_id = cid))
    returning id into nid;
    return json_build_object('id', nid, 'regraded', 0);
  end if;
  select correct into old_correct from questions where id = p_id;
  update questions set body = trim(p_body), options = opts, correct = cor, active = coalesce(p_active, active)
  where id = p_id returning id into nid;
  if old_correct is distinct from cor then
    update answers set is_correct = coalesce(override, choice is not null and choice = cor) where question_id = p_id;
    for a in select distinct attempt_id from answers where question_id = p_id loop
      perform _recalc_attempt(a); n := n + 1;
    end loop;
  end if;
  return json_build_object('id', nid, 'regraded', n);
end $function$
;

CREATE OR REPLACE FUNCTION public.admin_set_answer(p_token uuid, p_attempt uuid, p_question integer, p_correct boolean)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare me users := _admin(p_token); n answers; q questions; newv boolean; s int;
begin
  if me.id is null then return json_build_object('error','auth'); end if;
  select * into n from answers where attempt_id = p_attempt and question_id = p_question;
  if not found then return json_build_object('error','الإجابة غير موجودة'); end if;
  select * into q from questions where id = p_question;
  newv := coalesce(p_correct, n.choice is not null and n.choice = q.correct);
  update answers set override = p_correct, is_correct = newv where attempt_id = p_attempt and question_id = p_question;
  insert into answer_overrides(attempt_id, question_id, old_correct, new_correct, admin_id) values (p_attempt, p_question, n.is_correct, newv, me.id);
  perform _recalc_attempt(p_attempt);
  select score into s from attempts where id = p_attempt;
  return json_build_object('ok', true, 'score', s, 'is_correct', newv);
end $function$
;

CREATE OR REPLACE FUNCTION public.admin_set_dept(p_token uuid, p_user uuid, p_dept text)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  if (_admin(p_token)).id is null then return json_build_object('error','auth'); end if;
  if not (p_dept = any(_depts())) then return json_build_object('error','اختر القسم'); end if;
  update users set dept = p_dept where id = p_user;
  return json_build_object('ok', true);
end $function$
;

CREATE OR REPLACE FUNCTION public.admin_set_status(p_token uuid, p_id integer, p_status text)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare u users := _admin(p_token); c competitions;
begin
  if u.id is null then return json_build_object('error','auth'); end if;
  if p_status not in ('open','closed') then return json_build_object('error','حالة غير صحيحة'); end if;
  select * into c from competitions where id = p_id;
  if not found then return json_build_object('error','المسابقة غير موجودة'); end if;
  if p_status = 'open' then
    if not exists (select 1 from questions where competition_id = p_id and active) then
      return json_build_object('error','أضف أسئلة للمسابقة قبل فتحها');
    end if;
    -- إن كان موعد الانتهاء قد مضى يُلغى، حتى تفتح المسابقة فعلاً
    update competitions set status = 'open', ends_at = case when ends_at is not null and ends_at < now() then null else ends_at end
    where id = p_id returning * into c;
  else
    update competitions set status = 'closed' where id = p_id returning * into c;
  end if;
  return json_build_object('ok', true, 'status', c.status, 'available', _available(c));
end $function$
;

CREATE OR REPLACE FUNCTION public.admin_stage_board(p_token uuid, p_stage text)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare me users := _admin(p_token); st text := coalesce(nullif(p_stage,''),'الكل');
begin
  if me.id is null then return json_build_object('error','auth'); end if;
  return json_build_object(
    'stage', st, 'depts', _dept_board(st, null),
    'teachers', (select count(*) from users where role = 'teacher' and _peer(st, stage)),
    'top', (select coalesce(json_agg(x), '[]') from (
      select us.name, us.stage, us.subject, count(*) comps, sum(a.score) correct,
        round(avg(a.score * 100.0 / nullif(array_length(a.q_order,1),0))) avg_pct, sum(a.total_ms) total_ms
      from attempts a join users us on us.id = a.user_id where a.status = 'done' and _peer(st, us.stage)
      group by us.id order by sum(a.score) desc, avg(a.score * 1.0 / nullif(array_length(a.q_order,1),0)) desc, sum(a.total_ms) asc limit 10) x),
    'winners', (select coalesce(json_agg(w order by w.created_at desc), '[]') from (
      select c.id, c.title, c.kind, c.status, c.created_at,
        (select count(*) from attempts a join users us on us.id = a.user_id where a.competition_id = c.id and a.status = 'done' and _peer(st, us.stage)) participants,
        (select coalesce(json_agg(p order by p.rank, p.finished_at), '[]') from (
          select * from (select rank() over (order by a.score desc, a.finished_at asc) rank, us.name, us.stage, us.subject, a.score,
              array_length(a.q_order,1) total, a.finished_at
            from attempts a join users us on us.id = a.user_id
            where a.competition_id = c.id and a.status = 'done' and _peer(st, us.stage)) z where z.rank <= 3) p) podium,
        (select coalesce(json_agg(us.name order by a.finished_at), '[]') from attempts a join users us on us.id = a.user_id
          where a.competition_id = c.id and a.status = 'done' and _peer(st, us.stage) and a.score = array_length(a.q_order,1)) perfect
      from competitions c
      where exists (select 1 from attempts a join users us on us.id = a.user_id where a.competition_id = c.id and a.status = 'done' and _peer(st, us.stage))) w));
end $function$
;

CREATE OR REPLACE FUNCTION public.admin_teachers(p_token uuid)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
begin
  if (_admin(p_token)).id is null then return json_build_object('error','auth'); end if;
  return (select coalesce(json_agg(x order by x.created_at desc), '[]') from (
    select us.id, us.name, us.login as phone, us.role, us.stage, us.subject, us.dept, us.active, us.created_at, us.last_login,
      count(a.id) filter (where a.status = 'done') comps,
      coalesce(sum(a.score) filter (where a.status = 'done'), 0) correct,
      round(avg(a.score * 100.0 / nullif(array_length(a.q_order,1),0)) filter (where a.status = 'done')) avg_pct
    from users us left join attempts a on a.user_id = us.id group by us.id) x);
end $function$
;

CREATE OR REPLACE FUNCTION public.admin_update_user(p_token uuid, p_user uuid, p_active boolean, p_role text, p_new_password text)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
declare me users := _admin(p_token);
begin
  if me.id is null then return json_build_object('error','auth'); end if;
  if p_user = me.id and (p_active = false or p_role = 'teacher') then return json_build_object('error','لا يمكنك إيقاف حسابك أو إلغاء صلاحيتك بنفسك'); end if;
  if p_role is not null and p_role not in ('teacher','admin') then return json_build_object('error','صلاحية غير صحيحة'); end if;
  if p_new_password is not null and length(p_new_password) < 6 then return json_build_object('error','كلمة المرور 6 أحرف على الأقل'); end if;
  update users set active = coalesce(p_active, active), role = coalesce(p_role, role),
    pass_hash = case when p_new_password is not null then crypt(p_new_password, gen_salt('bf')) else pass_hash end
  where id = p_user;
  if p_new_password is not null or p_active = false then delete from sessions where user_id = p_user; end if;
  return json_build_object('ok', true);
end $function$
;

CREATE OR REPLACE FUNCTION public.change_password(p_token uuid, p_old text, p_new text)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
declare u users := _user(p_token);
begin
  if u.id is null then return json_build_object('error','auth'); end if;
  if crypt(coalesce(p_old,''), u.pass_hash) <> u.pass_hash then return json_build_object('error','كلمة المرور الحالية غير صحيحة'); end if;
  if length(coalesce(p_new,'')) < 6 then return json_build_object('error','كلمة المرور الجديدة 6 أحرف على الأقل'); end if;
  if p_new = u.login then return json_build_object('error','اختر كلمة مرور غير رقم جوالك'); end if;
  update users set pass_hash = crypt(p_new, gen_salt('bf')), must_change = false where id = u.id;
  delete from sessions where user_id = u.id and token <> p_token;
  return json_build_object('ok', true);
end $function$
;

CREATE OR REPLACE FUNCTION public.comp_answer_key(p_token uuid, p_comp integer)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare u users := _user(p_token); c competitions; a attempts;
begin
  if u.id is null then return json_build_object('error','auth'); end if;
  select * into c from competitions where id = p_comp;
  if not found or not _visible(c, u) then return json_build_object('error','غير متاح'); end if;
  if c.status <> 'closed' then return json_build_object('error','تظهر الإجابات الصحيحة بعد انتهاء التحدي'); end if;
  select * into a from attempts where competition_id = p_comp and user_id = u.id and status in ('done','preview');
  return json_build_object('title', c.title, 'kind', c.kind, 'mine', a.id is not null, 'score', a.score, 'total', array_length(a.q_order,1),
    'items', (select coalesce(json_agg(json_build_object('body', q.body, 'options', q.options, 'correct', q.correct, 'explain', q.explain,
        'answered', n.attempt_id is not null, 'choice', n.choice, 'ok', n.is_correct, 'text', n.text_answer)
        order by (n.attempt_id is null), n.answered_at, q.sort, q.id), '[]')
      from questions q left join answers n on n.question_id = q.id and n.attempt_id = a.id
      where q.competition_id = p_comp and (q.active or n.attempt_id is not null)));
end $function$
;

CREATE OR REPLACE FUNCTION public.comp_leaderboard(p_token uuid, p_comp integer)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare u users := _user(p_token); c competitions;
begin
  if u.id is null then return json_build_object('error','auth'); end if;
  select * into c from competitions where id = p_comp;
  if not found or not _visible(c, u) then return json_build_object('error','غير متاح'); end if;
  return json_build_object('title', c.title, 'stage', u.stage, 'rows', (select coalesce(json_agg(r), '[]') from (
    select rank() over (order by a.score desc, a.finished_at asc) as rank, us.name, us.stage, us.subject, a.score,
      array_length(a.q_order,1) as total, a.total_ms, a.finished_at, us.id = u.id as me
    from attempts a join users us on us.id = a.user_id
    where a.competition_id = p_comp and a.status = 'done' and (_peer(u.stage, us.stage) or us.id = u.id)
    order by a.score desc, a.finished_at asc limit 10) r));
end $function$
;

CREATE OR REPLACE FUNCTION public.delete_fun_fact(p_token uuid, p_id integer)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare u users := _user(p_token);
begin
  if u.id is null then return json_build_object('error','auth'); end if;
  if exists (select 1 from questions where fact_id = p_id) then return json_build_object('error','استُخدمت هذه المعلومة في مسابقة ولا يمكن حذفها'); end if;
  delete from fun_facts where id = p_id and user_id = u.id;
  return json_build_object('ok', true);
end $function$
;

CREATE OR REPLACE FUNCTION public.login(p_login text, p_password text)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
declare l text := _norm_login(p_login); u users; f auth_fails; t uuid;
begin
  select * into f from auth_fails where login = l;
  if found and f.count >= 6 and f.last_at > now() - interval '15 minutes' then
    return json_build_object('error','محاولات كثيرة خاطئة. حاول بعد 15 دقيقة');
  end if;
  select * into u from users where login = l;
  if not found or crypt(coalesce(p_password,''), u.pass_hash) <> u.pass_hash then
    insert into auth_fails(login, count, last_at) values (l, 1, now())
    on conflict (login) do update set count = case when auth_fails.last_at > now() - interval '15 minutes' then auth_fails.count + 1 else 1 end, last_at = now();
    return json_build_object('error','رقم الجوال أو كلمة المرور غير صحيحة');
  end if;
  if not u.active then return json_build_object('error','الحساب موقوف. تواصل مع إدارة المسابقات'); end if;
  delete from auth_fails where login = l;
  delete from sessions where user_id = u.id and expires_at < now();
  update users set last_login = now() where id = u.id;
  insert into sessions(user_id) values (u.id) returning token into t;
  return json_build_object('token', t, 'user', _user_json(u));
end $function$
;

CREATE OR REPLACE FUNCTION public.logout(p_token uuid)
 RETURNS json
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  delete from sessions where token = p_token; select json_build_object('ok', true);
$function$
;

CREATE OR REPLACE FUNCTION public.me(p_token uuid)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare u users := _user(p_token);
begin
  if u.id is null then return json_build_object('error','auth'); end if;
  return json_build_object('user', _user_json(u));
end $function$
;

CREATE OR REPLACE FUNCTION public.memory_flip(p_token uuid, p_attempt uuid, p_pos integer)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare u users := _user(p_token); a attempts; c competitions; el int; qid int; oq int; other int; face text; ofs text; tot int; fin boolean := false;
begin
  if u.id is null then return json_build_object('error','auth'); end if;
  select * into a from attempts where id = p_attempt and user_id = u.id for update;
  if not found then return json_build_object('error','محاولة غير موجودة'); end if;
  select * into c from competitions where id = a.competition_id;
  if c.kind <> 'memory' or a.status = 'done' or a.served_at is null then return json_build_object('error','stale'); end if;
  el := (extract(epoch from now() - a.served_at) * 1000)::int;
  if el >= c.time_limit * 1000 + 2000 then return json_build_object('expired', true); end if;
  if p_pos is null or p_pos < 0 or p_pos >= jsonb_array_length(a.board) then return json_build_object('error','stale'); end if;
  qid := (a.board -> p_pos ->> 0)::int;
  if exists (select 1 from answers where attempt_id = a.id and question_id = qid) then return json_build_object('error','stale'); end if;
  face := _mem_face(a, p_pos);
  if a.mem_open is null or a.mem_open = p_pos then
    update attempts set mem_open = p_pos where id = a.id;
    return json_build_object('pos', p_pos, 'face', face, 'first', true);
  end if;
  other := a.mem_open; oq := (a.board -> other ->> 0)::int; ofs := _mem_face(a, other);
  tot := array_length(a.q_order,1);
  if oq = qid then
    insert into answers(attempt_id, question_id, choice, is_correct, ms) values (a.id, qid, 0, true, least(el, c.time_limit * 1000));
    update attempts set mem_open = null, moves = moves + 1, score = score + 1 where id = a.id returning * into a;
    if (select count(*) from answers where attempt_id = a.id) >= tot then
      update attempts set status = 'done', finished_at = now(), served_at = null, total_ms = least(el, c.time_limit * 1000), current_idx = tot
      where id = a.id returning * into a;
      fin := true;
    end if;
    return json_build_object('pos', p_pos, 'face', face, 'other', other, 'other_face', ofs, 'match', true, 'score', a.score, 'moves', a.moves, 'finished', fin);
  end if;
  update attempts set mem_open = null, moves = moves + 1 where id = a.id returning * into a;
  return json_build_object('pos', p_pos, 'face', face, 'other', other, 'other_face', ofs, 'match', false, 'score', a.score, 'moves', a.moves, 'finished', false);
end $function$
;

CREATE OR REPLACE FUNCTION public.my_review(p_token uuid, p_attempt uuid)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare u users := _user(p_token); a attempts; c competitions;
begin
  if u.id is null then return json_build_object('error','auth'); end if;
  select * into a from attempts where id = p_attempt and user_id = u.id;
  if not found or a.status <> 'done' then return json_build_object('error','غير متاح'); end if;
  select * into c from competitions where id = a.competition_id;
  if c.status <> 'closed' then return json_build_object('error','تُتاح مراجعة الإجابات بعد إغلاق المسابقة'); end if;
  return json_build_object('title', c.title, 'kind', c.kind, 'moves', a.moves, 'items', (select coalesce(json_agg(json_build_object(
      'body', q.body, 'options', q.options, 'correct', q.correct, 'choice', n.choice, 'ok', n.is_correct, 'ms', n.ms, 'text', n.text_answer, 'explain', q.explain) order by n.answered_at), '[]')
    from answers n join questions q on q.id = n.question_id where n.attempt_id = a.id));
end $function$
;

CREATE OR REPLACE FUNCTION public.next_question(p_token uuid, p_attempt uuid)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare u users := _user(p_token); a attempts; c competitions; lim int; q questions; el int; lt text[]; w text; i int;
begin
  if u.id is null then return json_build_object('error','auth'); end if;
  select * into a from attempts where id = p_attempt and user_id = u.id for update;
  if not found then return json_build_object('error','محاولة غير موجودة'); end if;
  select * into c from competitions where id = a.competition_id;
  lim := c.time_limit;

  if c.kind = 'memory' then
    if a.status not in ('done','preview') and a.served_at is not null then
      el := (extract(epoch from now() - a.served_at) * 1000)::int;
      if el >= lim * 1000 + 2000 then
        insert into answers(attempt_id, question_id, choice, is_correct, ms)
        select a.id, x, null, false, lim * 1000 from unnest(a.q_order) x
        where not exists (select 1 from answers n where n.attempt_id = a.id and n.question_id = x);
        update attempts set status = 'done', finished_at = now(), served_at = null, mem_open = null, total_ms = lim * 1000,
          current_idx = array_length(q_order,1) where id = a.id returning * into a;
      end if;
    end if;
    if a.status in ('done','preview') then
      return json_build_object('done', true, 'preview', a.preview, 'marks', (select coalesce(json_agg(n.is_correct order by array_position(a.q_order, n.question_id)), '[]') from answers n where n.attempt_id = a.id), 'kind', c.kind, 'score', a.score, 'total', array_length(a.q_order,1), 'total_ms', a.total_ms,
        'moves', a.moves, 'rank', _srank(a.id, u.stage), 'competition_id', c.id, 'title', c.title);
    end if;
    if a.served_at is null then update attempts set served_at = now() where id = a.id returning * into a; end if;
    return json_build_object('kind', 'memory', 'title', c.title, 'time_limit', lim, 'total', array_length(a.q_order,1),
      'cells', jsonb_array_length(a.board), 'score', a.score, 'moves', a.moves,
      'remaining_ms', greatest(0, lim * 1000 - (extract(epoch from now() - a.served_at) * 1000)::int),
      'matched', (select coalesce(json_agg(json_build_object('p', p - 1, 't', _mem_face(a, (p - 1)::int))), '[]')
                  from jsonb_array_elements(a.board) with ordinality e(v, p)
                  where exists (select 1 from answers n where n.attempt_id = a.id and n.question_id = (v ->> 0)::int)),
      'open', case when a.mem_open is null then null else json_build_object('p', a.mem_open, 't', _mem_face(a, a.mem_open)) end);
  end if;

  loop
    if a.status in ('done','preview') or a.current_idx >= array_length(a.q_order,1) then
      if a.status not in ('done','preview') then
        update attempts set status = 'done', finished_at = now(), served_at = null where id = a.id returning * into a;
      end if;
      return json_build_object('done', true, 'preview', a.preview, 'marks', (select coalesce(json_agg(n.is_correct order by array_position(a.q_order, n.question_id)), '[]') from answers n where n.attempt_id = a.id), 'kind', c.kind, 'score', a.score, 'total', array_length(a.q_order,1), 'total_ms', a.total_ms,
        'rank', _srank(a.id, u.stage), 'competition_id', c.id, 'title', c.title);
    end if;
    exit when a.served_at is null;
    el := (extract(epoch from now() - a.served_at) * 1000)::int;
    exit when el < lim * 1000 + 2000;
    insert into answers(attempt_id, question_id, choice, is_correct, ms)
    values (a.id, a.q_order[a.current_idx + 1], null, false, lim * 1000) on conflict do nothing;
    update attempts set current_idx = current_idx + 1, served_at = null, total_ms = total_ms + lim * 1000
    where id = a.id returning * into a;
  end loop;
  if a.served_at is null then update attempts set served_at = now() where id = a.id returning * into a; end if;
  select * into q from questions where id = a.q_order[a.current_idx + 1];
  if c.kind = 'scramble' then
    w := regexp_replace(q.options[1], '[\sـً-ٰٟ]', '', 'g');
    for i in 1..6 loop
      select array_agg(ch order by random()) into lt from regexp_split_to_table(w, '') ch;
      exit when array_to_string(lt, '') <> w;
    end loop;
  end if;
  return json_build_object('kind', c.kind, 'index', a.current_idx, 'total', array_length(a.q_order,1), 'title', c.title, 'time_limit', lim,
    'id', q.id, 'body', q.body, 'options', case when c.kind in ('scramble','order') then null else to_json(q.options) end, 'steps', case when c.kind = 'order' then to_json(_shuffle_diff(q.options)) end, 'letters', lt, 'score', a.score,
    'remaining_ms', greatest(0, lim * 1000 - (extract(epoch from now() - a.served_at) * 1000)::int));
end $function$
;

CREATE OR REPLACE FUNCTION public.request_password_reset(p_phone text, p_name text)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
declare l text := _norm_login(p_phone); u users;
begin
  if l !~ '^05[0-9]{8}$' then return json_build_object('error','اكتب رقم الجوال بصيغة 05XXXXXXXX'); end if;
  if length(trim(coalesce(p_name,''))) < 3 then return json_build_object('error','اكتب اسمك كما سجّلته'); end if;
  if (select count(*) from password_requests where created_at > now() - interval '1 hour') > 60 then
    return json_build_object('error','الخدمة مشغولة، حاول بعد قليل');
  end if;
  select * into u from users where login = l and role = 'teacher' and active;
  if found and _norm_name(u.name) = _norm_name(p_name) then
    update users set pass_hash = crypt(l, gen_salt('bf')), must_change = true where id = u.id;
    delete from sessions where user_id = u.id;
    delete from auth_fails where login = l;
    update password_requests set status = 'dismissed', handled_at = now() where login = l and status = 'pending';
    insert into password_requests(login, name, user_id, status) values (l, left(trim(p_name),80), u.id, 'auto');
    return json_build_object('ok', true, 'reset', true);
  end if;
  if found and not exists (select 1 from password_requests where login = l and status = 'pending') then
    insert into password_requests(login, name, user_id) values (l, left(trim(p_name),80), u.id);
  end if;
  return json_build_object('ok', true, 'reset', false);
end $function$
;

CREATE OR REPLACE FUNCTION public.signup(p_name text, p_phone text, p_password text, p_stage text, p_subject text)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'extensions'
AS $function$
declare l text := _norm_login(p_phone); u users; t uuid;
begin
  if array_length(regexp_split_to_array(trim(coalesce(p_name,'')), '\s+'), 1) < 2 then return json_build_object('error','اكتب الاسم الثلاثي'); end if;
  if l !~ '^05[0-9]{8}$' then return json_build_object('error','رقم الجوال غير صحيح، اكتبه بصيغة 05XXXXXXXX'); end if;
  if length(coalesce(p_password,'')) < 6 then return json_build_object('error','كلمة المرور 6 أحرف على الأقل'); end if;
  if coalesce(p_stage,'') not in ('المتوسطة','الثانوية','المتوسطة والثانوية') then return json_build_object('error','اختر المرحلة'); end if;
  if length(trim(coalesce(p_subject,''))) = 0 then return json_build_object('error','اكتب التخصص'); end if;
  if exists (select 1 from users where login = l) then return json_build_object('error','رقم الجوال مسجّل مسبقاً، سجّل الدخول بدلاً من ذلك'); end if;
  insert into users(name, login, pass_hash, stage, subject, dept, last_login)
  values (left(regexp_replace(trim(p_name),'\s+',' ','g'),80), l, crypt(p_password, gen_salt('bf')), p_stage, left(trim(p_subject),60), _dept_guess(p_subject), now())
  returning * into u;
  insert into sessions(user_id) values (u.id) returning token into t;
  return json_build_object('token', t, 'user', _user_json(u));
end $function$
;

CREATE OR REPLACE FUNCTION public.start_attempt(p_token uuid, p_comp integer)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare u users := _user(p_token); c competitions; a attempts; ord int[]; brd jsonb;
begin
  if u.id is null then return json_build_object('error','auth'); end if;
  select * into c from competitions where id = p_comp;
  if not found or not _visible(c, u) then return json_build_object('error','المسابقة غير متاحة'); end if;
  select * into a from attempts where competition_id = p_comp and user_id = u.id;
  if found then return json_build_object('attempt_id', a.id, 'status', a.status); end if;
  if not _available(c) then return json_build_object('error','المسابقة غير مفتوحة حالياً'); end if;
  select array_agg(id) into ord from (select id from questions where competition_id = p_comp and active
    and source_user is distinct from u.id order by random() limit c.max_questions) q;
  if ord is null or (c.kind = 'memory' and array_length(ord,1) < 2) then return json_build_object('error','لم تُضف أسئلة لهذه المسابقة بعد'); end if;
  if c.kind = 'memory' then
    select jsonb_agg(jsonb_build_array(qid, side) order by random()) into brd
    from unnest(ord) qid cross join (values (0),(1)) s(side);
  end if;
  insert into attempts(competition_id, user_id, q_order, board) values (p_comp, u.id, ord, brd) returning * into a;
  return json_build_object('attempt_id', a.id, 'status', a.status);
end $function$
;

CREATE OR REPLACE FUNCTION public.submit_answer(p_token uuid, p_attempt uuid, p_question integer, p_choice integer)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare u users := _user(p_token); a attempts; c competitions; lim int; q questions; el int; ok boolean; ch smallint := p_choice; mx int;
begin
  if u.id is null then return json_build_object('error','auth'); end if;
  select * into a from attempts where id = p_attempt and user_id = u.id for update;
  if not found then return json_build_object('error','محاولة غير موجودة'); end if;
  select * into c from competitions where id = a.competition_id;
  if c.kind not in ('mcq','tf','guess') then return json_build_object('error','stale'); end if;
  if a.status = 'done' or a.served_at is null or a.q_order[a.current_idx + 1] <> p_question then return json_build_object('error','stale'); end if;
  lim := c.time_limit; mx := case when c.kind = 'tf' then 1 else 3 end;
  el := (extract(epoch from now() - a.served_at) * 1000)::int;
  if el > lim * 1000 + 2000 or ch is null or ch not between 0 and mx then ch := null; end if;
  select * into q from questions where id = p_question;
  ok := ch is not null and ch = q.correct;
  insert into answers(attempt_id, question_id, choice, is_correct, ms) values (a.id, p_question, ch, ok, least(el, lim * 1000)) on conflict do nothing;
  update attempts set current_idx = current_idx + 1, served_at = null, score = score + case when ok then 1 else 0 end,
    total_ms = total_ms + least(el, lim * 1000) where id = a.id returning * into a;
  if a.current_idx >= array_length(a.q_order,1) then
    update attempts set status = 'done', finished_at = now() where id = a.id;
  end if;
  return json_build_object('is_correct', ok, 'correct', q.correct, 'score', a.score, 'finished', a.current_idx >= array_length(a.q_order,1));
end $function$
;

CREATE OR REPLACE FUNCTION public.submit_feedback(p_token uuid, p_kind text, p_body text)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare u users := _user(p_token); b text := trim(coalesce(p_body,''));
begin
  if u.id is null then return json_build_object('error','auth'); end if;
  if p_kind not in ('idea','note') then return json_build_object('error','اختر نوع الرسالة'); end if;
  if length(b) < 5 then return json_build_object('error','اكتب فكرتك أو ملاحظتك بوضوح'); end if;
  if length(b) > 600 then return json_build_object('error','اختصر الرسالة إلى 600 حرف'); end if;
  if (select count(*) from feedback where user_id = u.id and created_at > now() - interval '1 day') >= 5 then
    return json_build_object('error','وصلت إلى 5 رسائل اليوم، شكراً لحماسك! أكمل غداً');
  end if;
  insert into feedback(user_id, kind, body) values (u.id, p_kind, b);
  return json_build_object('ok', true);
end $function$
;

CREATE OR REPLACE FUNCTION public.submit_fun_fact(p_token uuid, p_fact text)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare u users := _user(p_token); f text := regexp_replace(trim(coalesce(p_fact,'')), '\s+', ' ', 'g');
begin
  if u.id is null then return json_build_object('error','auth'); end if;
  if length(f) < 8 then return json_build_object('error','اكتب معلومة أوضح (8 أحرف على الأقل)'); end if;
  if length(f) > 200 then return json_build_object('error','اختصر المعلومة إلى 200 حرف'); end if;
  if (select count(*) from fun_facts where user_id = u.id and status <> 'rejected') >= 3 then
    return json_build_object('error','يمكنك مشاركة 3 معلومات كحد أقصى');
  end if;
  insert into fun_facts(user_id, fact) values (u.id, f);
  return json_build_object('ok', true);
end $function$
;

CREATE OR REPLACE FUNCTION public.submit_order(p_token uuid, p_attempt uuid, p_question integer, p_steps text[])
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare u users := _user(p_token); a attempts; c competitions; lim int; q questions; el int; ok boolean; ch smallint; txt text;
begin
  if u.id is null then return json_build_object('error','auth'); end if;
  select * into a from attempts where id = p_attempt and user_id = u.id for update;
  if not found then return json_build_object('error','محاولة غير موجودة'); end if;
  select * into c from competitions where id = a.competition_id;
  if c.kind <> 'order' then return json_build_object('error','stale'); end if;
  if a.status = 'done' or a.served_at is null or a.q_order[a.current_idx + 1] <> p_question then return json_build_object('error','stale'); end if;
  lim := c.time_limit;
  el := (extract(epoch from now() - a.served_at) * 1000)::int;
  select * into q from questions where id = p_question;
  if el > lim * 1000 + 2000 or coalesce(array_length(p_steps,1),0) = 0 then ch := null; ok := false;
  else ok := p_steps = q.options; ch := case when ok then 0 else 1 end; txt := left(array_to_string(p_steps, ' ← '), 600); end if;
  insert into answers(attempt_id, question_id, choice, is_correct, ms, text_answer) values (a.id, p_question, ch, ok, least(el, lim * 1000), txt) on conflict do nothing;
  update attempts set current_idx = current_idx + 1, served_at = null, score = score + case when ok then 1 else 0 end,
    total_ms = total_ms + least(el, lim * 1000) where id = a.id returning * into a;
  if a.current_idx >= array_length(a.q_order,1) then
    update attempts set status = 'done', finished_at = now() where id = a.id;
  end if;
  return json_build_object('is_correct', ok, 'steps', q.options, 'score', a.score, 'finished', a.current_idx >= array_length(a.q_order,1));
end $function$
;

CREATE OR REPLACE FUNCTION public.submit_word(p_token uuid, p_attempt uuid, p_question integer, p_word text)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare u users := _user(p_token); a attempts; c competitions; lim int; q questions; el int; ok boolean; ch smallint; txt text := left(trim(coalesce(p_word,'')), 40);
begin
  if u.id is null then return json_build_object('error','auth'); end if;
  select * into a from attempts where id = p_attempt and user_id = u.id for update;
  if not found then return json_build_object('error','محاولة غير موجودة'); end if;
  select * into c from competitions where id = a.competition_id;
  if c.kind <> 'scramble' then return json_build_object('error','stale'); end if;
  if a.status = 'done' or a.served_at is null or a.q_order[a.current_idx + 1] <> p_question then return json_build_object('error','stale'); end if;
  lim := c.time_limit;
  el := (extract(epoch from now() - a.served_at) * 1000)::int;
  select * into q from questions where id = p_question;
  if el > lim * 1000 + 2000 or txt = '' then ch := null; ok := false; txt := null;
  else ok := _norm_word(txt) = _norm_word(q.options[1]); ch := case when ok then 0 else 1 end; end if;
  insert into answers(attempt_id, question_id, choice, is_correct, ms, text_answer) values (a.id, p_question, ch, ok, least(el, lim * 1000), txt) on conflict do nothing;
  update attempts set current_idx = current_idx + 1, served_at = null, score = score + case when ok then 1 else 0 end,
    total_ms = total_ms + least(el, lim * 1000) where id = a.id returning * into a;
  if a.current_idx >= array_length(a.q_order,1) then
    update attempts set status = 'done', finished_at = now() where id = a.id;
  end if;
  return json_build_object('is_correct', ok, 'word', q.options[1], 'score', a.score, 'finished', a.current_idx >= array_length(a.q_order,1));
end $function$
;

CREATE OR REPLACE FUNCTION public.teacher_home(p_token uuid)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare u users := _user(p_token);
begin
  if u.id is null then return json_build_object('error','auth'); end if;
  return json_build_object(
    'user', _user_json(u),
    'feedback', (select coalesce(json_agg(json_build_object('id', f.id, 'kind', f.kind, 'body', f.body, 'status', f.status, 'reply', f.reply, 'created_at', f.created_at) order by f.created_at desc), '[]')
       from (select * from feedback where user_id = u.id order by created_at desc limit 10) f), 'depts', _dept_board(u.stage, null),
    'facts', (select coalesce(json_agg(json_build_object('id', f.id, 'fact', f.fact, 'status', f.status,
       'used', exists (select 1 from questions q where q.fact_id = f.id)) order by f.created_at), '[]') from fun_facts f where f.user_id = u.id),
    'stats', (select json_build_object(
        'done', count(*) filter (where a.status = 'done'),
        'avg_pct', round(avg(case when a.status = 'done' then a.score * 100.0 / nullif(array_length(a.q_order,1),0) end)),
        'correct', coalesce(sum(a.score) filter (where a.status = 'done'), 0),
        'best_rank', min(_srank(a.id, u.stage)) filter (where a.status = 'done'))
      from attempts a where a.user_id = u.id),
    'competitions', (select coalesce(json_agg(x order by x.sortkey, x.created_at desc), '[]') from (
      select c.id, c.title, c.description, c.stage_target, c.time_limit, c.status, c.starts_at, c.ends_at, c.created_at, c.kind,
        _available(c) as available,
        least(c.max_questions, (select count(*) from questions q where q.competition_id = c.id and q.active)) as q_count,
        (select count(*) from attempts a join users us on us.id = a.user_id where a.competition_id = c.id and a.status = 'done'
           and (_peer(u.stage, us.stage) or us.id = u.id)) as participants,
        (select json_build_object('id', a.id, 'status', a.status, 'score', a.score, 'total', array_length(a.q_order,1),
                 'total_ms', a.total_ms, 'moves', a.moves, 'finished_at', a.finished_at, 'rank', case when a.status = 'done' then _srank(a.id, u.stage) end)
           from attempts a where a.competition_id = c.id and a.user_id = u.id) as my,
        case when _available(c) then 0 else 1 end as sortkey
      from competitions c where _visible(c, u)) x));
end $function$
;

CREATE OR REPLACE FUNCTION public.teacher_leaderboards(p_token uuid)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare u users := _user(p_token);
begin
  if u.id is null then return json_build_object('error','auth'); end if;
  return (select coalesce(json_agg(x order by x.sortkey, x.created_at desc), '[]') from (
    select c.id, c.title, c.created_at, case when _available(c) then 0 else 1 end sortkey,
      (select count(*) from attempts a join users us on us.id = a.user_id where a.competition_id = c.id and a.status = 'done'
         and (_peer(u.stage, us.stage) or us.id = u.id)) as participants,
      (select json_build_object('rank', _srank(a.id, u.stage), 'score', a.score, 'total', array_length(a.q_order,1))
         from attempts a where a.competition_id = c.id and a.user_id = u.id and a.status = 'done') as mine,
      (select coalesce(json_agg(r), '[]') from (
        select rank() over (order by a.score desc, a.finished_at asc) as rank, us.name, us.subject, a.score,
          array_length(a.q_order,1) as total, us.id = u.id as me
        from attempts a join users us on us.id = a.user_id
        where a.competition_id = c.id and a.status = 'done' and (_peer(u.stage, us.stage) or us.id = u.id)
        order by a.score desc, a.finished_at asc limit 3) r) as rows
    from competitions c where _visible(c, u)) x);
end $function$
;

CREATE OR REPLACE FUNCTION public.update_profile(p_token uuid, p_name text, p_stage text, p_subject text, p_dept text DEFAULT NULL::text)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare u users := _user(p_token);
begin
  if u.id is null then return json_build_object('error','auth'); end if;
  if array_length(regexp_split_to_array(trim(coalesce(p_name,'')), '\s+'), 1) < 2 then return json_build_object('error','اكتب الاسم الثلاثي'); end if;
  if coalesce(p_stage,'') not in ('المتوسطة','الثانوية','المتوسطة والثانوية') and u.role <> 'admin' then return json_build_object('error','اختر المرحلة'); end if;
  if p_dept is not null and not (p_dept = any(_depts())) then return json_build_object('error','اختر القسم'); end if;
  update users set name = left(regexp_replace(trim(p_name),'\s+',' ','g'),80), stage = coalesce(p_stage, stage),
    subject = left(trim(coalesce(p_subject, subject)),60), dept = coalesce(p_dept, dept, _dept_guess(coalesce(p_subject, subject)))
  where id = u.id returning * into u;
  return json_build_object('user', _user_json(u));
end $function$
;

-- ---------------------------------------------------------------- المشغّل
drop trigger if exists attempts_preview_status on attempts;
create trigger attempts_preview_status before insert or update on attempts for each row execute function _preview_status();

-- ---------------------------------------------------------------- الأمان
-- كل الجداول مقفلة، والوصول فقط عبر الدوال (RPC)
alter table users enable row level security;
revoke all on users from anon, authenticated;
alter table sessions enable row level security;
revoke all on sessions from anon, authenticated;
alter table auth_fails enable row level security;
revoke all on auth_fails from anon, authenticated;
alter table competitions enable row level security;
revoke all on competitions from anon, authenticated;
alter table questions enable row level security;
revoke all on questions from anon, authenticated;
alter table attempts enable row level security;
revoke all on attempts from anon, authenticated;
alter table answers enable row level security;
revoke all on answers from anon, authenticated;
alter table answer_overrides enable row level security;
revoke all on answer_overrides from anon, authenticated;
alter table attempt_resets enable row level security;
revoke all on attempt_resets from anon, authenticated;
alter table password_requests enable row level security;
revoke all on password_requests from anon, authenticated;
alter table fun_facts enable row level security;
revoke all on fun_facts from anon, authenticated;
alter table feedback enable row level security;
revoke all on feedback from anon, authenticated;

-- الدوال الداخلية (تبدأ بـ _) لا تُستدعى من المتصفح
revoke all on function _admin(uuid) from public, anon, authenticated;
revoke all on function _available(competitions) from public, anon, authenticated;
revoke all on function _dept_board(text, integer) from public, anon, authenticated;
revoke all on function _dept_guess(text) from public, anon, authenticated;
revoke all on function _depts() from public, anon, authenticated;
revoke all on function _mem_face(attempts, integer) from public, anon, authenticated;
revoke all on function _norm_login(text) from public, anon, authenticated;
revoke all on function _norm_name(text) from public, anon, authenticated;
revoke all on function _norm_word(text) from public, anon, authenticated;
revoke all on function _peer(text, text) from public, anon, authenticated;
revoke all on function _preview_status() from public, anon, authenticated;
revoke all on function _rank(uuid) from public, anon, authenticated;
revoke all on function _recalc_attempt(uuid) from public, anon, authenticated;
revoke all on function _shuffle_diff(text[]) from public, anon, authenticated;
revoke all on function _srank(uuid, text) from public, anon, authenticated;
revoke all on function _user(uuid) from public, anon, authenticated;
revoke all on function _user_json(users) from public, anon, authenticated;
revoke all on function _visible(competitions, users) from public, anon, authenticated;

-- الدوال العامة التي تستدعيها الصفحات
grant execute on function admin_all_results(uuid) to anon, authenticated;
grant execute on function admin_allow_retake(uuid, uuid) to anon, authenticated;
grant execute on function admin_comp_top(uuid, integer, text) to anon, authenticated;
grant execute on function admin_competition(uuid, integer) to anon, authenticated;
grant execute on function admin_create_user(uuid, text, text, text, text, text, text) to anon, authenticated;
grant execute on function admin_delete_attempt(uuid, uuid) to anon, authenticated;
grant execute on function admin_delete_competition(uuid, integer) to anon, authenticated;
grant execute on function admin_delete_question(uuid, integer) to anon, authenticated;
grant execute on function admin_fact_status(uuid, integer, text) to anon, authenticated;
grant execute on function admin_feedback(uuid) to anon, authenticated;
grant execute on function admin_feedback_update(uuid, integer, text) to anon, authenticated;
grant execute on function admin_fun_facts(uuid) to anon, authenticated;
grant execute on function admin_generate_guess(uuid, integer) to anon, authenticated;
grant execute on function admin_overview(uuid) to anon, authenticated;
grant execute on function admin_password_requests(uuid) to anon, authenticated;
grant execute on function admin_preview_start(uuid, integer) to anon, authenticated;
grant execute on function admin_resolve_password_request(uuid, integer, text) to anon, authenticated;
grant execute on function admin_save_competition(uuid, integer, text, text, text, integer, integer, text, timestamp with time zone, timestamp with time zone, text) to anon, authenticated;
grant execute on function admin_save_question(uuid, integer, integer, text, text[], integer, boolean) to anon, authenticated;
grant execute on function admin_set_answer(uuid, uuid, integer, boolean) to anon, authenticated;
grant execute on function admin_set_dept(uuid, uuid, text) to anon, authenticated;
grant execute on function admin_set_status(uuid, integer, text) to anon, authenticated;
grant execute on function admin_stage_board(uuid, text) to anon, authenticated;
grant execute on function admin_teachers(uuid) to anon, authenticated;
grant execute on function admin_update_user(uuid, uuid, boolean, text, text) to anon, authenticated;
grant execute on function change_password(uuid, text, text) to anon, authenticated;
grant execute on function comp_answer_key(uuid, integer) to anon, authenticated;
grant execute on function comp_leaderboard(uuid, integer) to anon, authenticated;
grant execute on function delete_fun_fact(uuid, integer) to anon, authenticated;
grant execute on function login(text, text) to anon, authenticated;
grant execute on function logout(uuid) to anon, authenticated;
grant execute on function me(uuid) to anon, authenticated;
grant execute on function memory_flip(uuid, uuid, integer) to anon, authenticated;
grant execute on function my_review(uuid, uuid) to anon, authenticated;
grant execute on function next_question(uuid, uuid) to anon, authenticated;
grant execute on function request_password_reset(text, text) to anon, authenticated;
grant execute on function signup(text, text, text, text, text) to anon, authenticated;
grant execute on function start_attempt(uuid, integer) to anon, authenticated;
grant execute on function submit_answer(uuid, uuid, integer, integer) to anon, authenticated;
grant execute on function submit_feedback(uuid, text, text) to anon, authenticated;
grant execute on function submit_fun_fact(uuid, text) to anon, authenticated;
grant execute on function submit_order(uuid, uuid, integer, text[]) to anon, authenticated;
grant execute on function submit_word(uuid, uuid, integer, text) to anon, authenticated;
grant execute on function teacher_home(uuid) to anon, authenticated;
grant execute on function teacher_leaderboards(uuid) to anon, authenticated;
grant execute on function update_profile(uuid, text, text, text, text) to anon, authenticated;

-- ---------------------------------------------------------------- أول حساب إدارة
-- غيّر الاسم ورقم الجوال وكلمة المرور ثم شغّل هذا السطر مرة واحدة:
-- insert into users(name, login, pass_hash, role) values ('مدير النظام', '05XXXXXXXX', extensions.crypt('كلمة-مرور-قوية', extensions.gen_salt('bf')), 'admin');
