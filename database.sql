-- ============================================================
-- منصة مسابقات المعلمين — مجموعة المشكاة التعليمية
-- قاعدة بيانات Supabase / PostgreSQL (الإصدار 2: حسابات + مسابقات متعددة)
-- كل الجداول مقفلة بـ RLS ولا يُوصَل إليها إلا عبر الدوال (RPC) أدناه.
-- ============================================================

create extension if not exists pgcrypto with schema extensions;

-- ---------- الجداول ----------
create table if not exists users (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  login text not null unique,            -- رقم الجوال بصيغة 05XXXXXXXX (أو اسم مستخدم للمسؤول)
  pass_hash text not null,
  role text not null default 'teacher' check (role in ('teacher','admin')),
  stage text not null default '',
  subject text not null default '',
  active boolean not null default true,
  created_at timestamptz not null default now(),
  last_login timestamptz
);

create table if not exists sessions (
  token uuid primary key default gen_random_uuid(),
  user_id uuid not null references users(id) on delete cascade,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null default now() + interval '30 days'
);
create index if not exists sessions_user_idx on sessions(user_id);

create table if not exists auth_fails (
  login text primary key,
  count int not null default 0,
  last_at timestamptz not null default now()
);

create table if not exists competitions (
  id serial primary key,
  title text not null,
  description text not null default '',
  stage_target text not null default 'الكل',
  time_limit int not null default 60 check (time_limit between 10 and 600),
  max_questions int not null default 20 check (max_questions between 1 and 100),
  status text not null default 'draft' check (status in ('draft','open','closed')),
  starts_at timestamptz,
  ends_at timestamptz,
  created_at timestamptz not null default now()
);

create table if not exists questions (
  id serial primary key,
  competition_id int not null references competitions(id) on delete cascade,
  body text not null check (length(trim(body)) > 0),
  options text[] not null check (array_length(options, 1) = 4),
  correct smallint not null check (correct between 0 and 3),
  sort int not null default 0,
  active boolean not null default true,
  created_at timestamptz not null default now()
);
create index if not exists questions_comp_idx on questions(competition_id);

create table if not exists attempts (
  id uuid primary key default gen_random_uuid(),
  competition_id int not null references competitions(id) on delete cascade,
  user_id uuid not null references users(id) on delete cascade,
  q_order int[] not null,
  current_idx int not null default 0,
  served_at timestamptz,
  status text not null default 'in_progress' check (status in ('in_progress','done')),
  score int not null default 0,
  total_ms int not null default 0,
  started_at timestamptz not null default now(),
  finished_at timestamptz,
  unique (competition_id, user_id)
);
create index if not exists attempts_user_idx on attempts(user_id);

create table if not exists answers (
  attempt_id uuid not null references attempts(id) on delete cascade,
  question_id int not null references questions(id) on delete cascade,
  choice smallint,
  is_correct boolean not null,
  ms int not null,
  answered_at timestamptz not null default now(),
  primary key (attempt_id, question_id)
);
create index if not exists answers_q_idx on answers(question_id);

alter table users enable row level security;
alter table sessions enable row level security;
alter table auth_fails enable row level security;
alter table competitions enable row level security;
alter table questions enable row level security;
alter table attempts enable row level security;
alter table answers enable row level security;
revoke all on users, sessions, auth_fails, competitions, questions, attempts, answers from anon, authenticated;

-- ---------- دوال مساعدة داخلية ----------
create or replace function _norm_login(p text) returns text
language plpgsql immutable set search_path = public as $$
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
end $$;

create or replace function _user(p_token uuid) returns users
language sql security definer set search_path = public stable as $$
  select u.* from sessions s join users u on u.id = s.user_id
  where s.token = p_token and s.expires_at > now() and u.active;
$$;

create or replace function _available(c competitions) returns boolean
language sql stable as $$
  select c.status = 'open' and (c.starts_at is null or now() >= c.starts_at) and (c.ends_at is null or now() <= c.ends_at);
$$;

create or replace function _visible(c competitions, u users) returns boolean
language sql stable as $$
  select c.status <> 'draft' and (c.stage_target = 'الكل' or u.stage = c.stage_target or u.stage = 'المتوسطة والثانوية' or u.role = 'admin');
$$;

create or replace function _rank(p_attempt uuid) returns int
language sql security definer set search_path = public stable as $$
  select r::int from (select id, rank() over (order by score desc, total_ms asc) r
    from attempts where status = 'done' and competition_id = (select competition_id from attempts where id = p_attempt)) x
  where id = p_attempt;
$$;

create or replace function _user_json(u users) returns json
language sql immutable as $$
  select json_build_object('id', u.id, 'name', u.name, 'login', u.login, 'role', u.role, 'stage', u.stage, 'subject', u.subject, 'created_at', u.created_at);
$$;

-- ---------- الحسابات ----------
create or replace function signup(p_name text, p_phone text, p_password text, p_stage text, p_subject text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare l text := _norm_login(p_phone); u users; t uuid;
begin
  if array_length(regexp_split_to_array(trim(coalesce(p_name,'')), '\s+'), 1) < 2 then return json_build_object('error','اكتب الاسم الثلاثي'); end if;
  if l !~ '^05[0-9]{8}$' then return json_build_object('error','رقم الجوال غير صحيح، اكتبه بصيغة 05XXXXXXXX'); end if;
  if length(coalesce(p_password,'')) < 6 then return json_build_object('error','كلمة المرور 6 أحرف على الأقل'); end if;
  if coalesce(p_stage,'') not in ('المتوسطة','الثانوية','المتوسطة والثانوية') then return json_build_object('error','اختر المرحلة'); end if;
  if length(trim(coalesce(p_subject,''))) = 0 then return json_build_object('error','اكتب التخصص'); end if;
  if exists (select 1 from users where login = l) then return json_build_object('error','رقم الجوال مسجّل مسبقاً، سجّل الدخول بدلاً من ذلك'); end if;
  insert into users(name, login, pass_hash, stage, subject, last_login)
  values (left(regexp_replace(trim(p_name),'\s+',' ','g'),80), l, crypt(p_password, gen_salt('bf')), p_stage, left(trim(p_subject),60), now())
  returning * into u;
  insert into sessions(user_id) values (u.id) returning token into t;
  return json_build_object('token', t, 'user', _user_json(u));
end $$;

create or replace function login(p_login text, p_password text)
returns json language plpgsql security definer set search_path = public, extensions as $$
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
end $$;

create or replace function logout(p_token uuid) returns json
language sql security definer set search_path = public as $$
  delete from sessions where token = p_token; select json_build_object('ok', true);
$$;

create or replace function me(p_token uuid) returns json
language plpgsql security definer set search_path = public as $$
declare u users := _user(p_token);
begin
  if u.id is null then return json_build_object('error','auth'); end if;
  return json_build_object('user', _user_json(u));
end $$;

create or replace function update_profile(p_token uuid, p_name text, p_stage text, p_subject text)
returns json language plpgsql security definer set search_path = public as $$
declare u users := _user(p_token);
begin
  if u.id is null then return json_build_object('error','auth'); end if;
  if array_length(regexp_split_to_array(trim(coalesce(p_name,'')), '\s+'), 1) < 2 then return json_build_object('error','اكتب الاسم الثلاثي'); end if;
  if coalesce(p_stage,'') not in ('المتوسطة','الثانوية','المتوسطة والثانوية') and u.role <> 'admin' then return json_build_object('error','اختر المرحلة'); end if;
  update users set name = left(regexp_replace(trim(p_name),'\s+',' ','g'),80), stage = coalesce(p_stage, stage), subject = left(trim(coalesce(p_subject, subject)),60)
  where id = u.id returning * into u;
  return json_build_object('user', _user_json(u));
end $$;

create or replace function change_password(p_token uuid, p_old text, p_new text)
returns json language plpgsql security definer set search_path = public, extensions as $$
declare u users := _user(p_token);
begin
  if u.id is null then return json_build_object('error','auth'); end if;
  if crypt(coalesce(p_old,''), u.pass_hash) <> u.pass_hash then return json_build_object('error','كلمة المرور الحالية غير صحيحة'); end if;
  if length(coalesce(p_new,'')) < 6 then return json_build_object('error','كلمة المرور الجديدة 6 أحرف على الأقل'); end if;
  update users set pass_hash = crypt(p_new, gen_salt('bf')) where id = u.id;
  delete from sessions where user_id = u.id and token <> p_token;
  return json_build_object('ok', true);
end $$;

-- ---------- المعلم ----------
create or replace function teacher_home(p_token uuid) returns json
language plpgsql security definer set search_path = public as $$
declare u users := _user(p_token);
begin
  if u.id is null then return json_build_object('error','auth'); end if;
  return json_build_object(
    'user', _user_json(u),
    'stats', (select json_build_object(
        'done', count(*) filter (where a.status = 'done'),
        'avg_pct', round(avg(case when a.status = 'done' then a.score * 100.0 / nullif(array_length(a.q_order,1),0) end)),
        'correct', coalesce(sum(a.score) filter (where a.status = 'done'), 0),
        'best_rank', min(_rank(a.id)) filter (where a.status = 'done'))
      from attempts a where a.user_id = u.id),
    'competitions', (select coalesce(json_agg(x order by x.sortkey, x.created_at desc), '[]') from (
      select c.id, c.title, c.description, c.stage_target, c.time_limit, c.status, c.starts_at, c.ends_at, c.created_at,
        _available(c) as available,
        least(c.max_questions, (select count(*) from questions q where q.competition_id = c.id and q.active)) as q_count,
        (select count(*) from attempts a where a.competition_id = c.id and a.status = 'done') as participants,
        (select json_build_object('id', a.id, 'status', a.status, 'score', a.score, 'total', array_length(a.q_order,1),
                 'total_ms', a.total_ms, 'finished_at', a.finished_at, 'rank', case when a.status = 'done' then _rank(a.id) end)
           from attempts a where a.competition_id = c.id and a.user_id = u.id) as my,
        case when _available(c) then 0 else 1 end as sortkey
      from competitions c where _visible(c, u)) x));
end $$;

create or replace function start_attempt(p_token uuid, p_comp int)
returns json language plpgsql security definer set search_path = public as $$
declare u users := _user(p_token); c competitions; a attempts; ord int[];
begin
  if u.id is null then return json_build_object('error','auth'); end if;
  select * into c from competitions where id = p_comp;
  if not found or not _visible(c, u) then return json_build_object('error','المسابقة غير متاحة'); end if;
  select * into a from attempts where competition_id = p_comp and user_id = u.id;
  if found then return json_build_object('attempt_id', a.id, 'status', a.status); end if;
  if not _available(c) then return json_build_object('error','المسابقة غير مفتوحة حالياً'); end if;
  select array_agg(id) into ord from (select id from questions where competition_id = p_comp and active order by random() limit c.max_questions) q;
  if ord is null then return json_build_object('error','لم تُضف أسئلة لهذه المسابقة بعد'); end if;
  insert into attempts(competition_id, user_id, q_order) values (p_comp, u.id, ord) returning * into a;
  return json_build_object('attempt_id', a.id, 'status', a.status);
end $$;

create or replace function next_question(p_token uuid, p_attempt uuid)
returns json language plpgsql security definer set search_path = public as $$
declare u users := _user(p_token); a attempts; c competitions; lim int; q questions; el int;
begin
  if u.id is null then return json_build_object('error','auth'); end if;
  select * into a from attempts where id = p_attempt and user_id = u.id for update;
  if not found then return json_build_object('error','محاولة غير موجودة'); end if;
  select * into c from competitions where id = a.competition_id;
  lim := c.time_limit;
  loop
    if a.status = 'done' or a.current_idx >= array_length(a.q_order,1) then
      if a.status <> 'done' then
        update attempts set status = 'done', finished_at = now(), served_at = null where id = a.id returning * into a;
      end if;
      return json_build_object('done', true, 'score', a.score, 'total', array_length(a.q_order,1), 'total_ms', a.total_ms,
        'rank', _rank(a.id), 'competition_id', c.id, 'title', c.title);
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
  return json_build_object('index', a.current_idx, 'total', array_length(a.q_order,1), 'title', c.title, 'time_limit', lim,
    'id', q.id, 'body', q.body, 'options', q.options, 'score', a.score,
    'remaining_ms', greatest(0, lim * 1000 - (extract(epoch from now() - a.served_at) * 1000)::int));
end $$;

create or replace function submit_answer(p_token uuid, p_attempt uuid, p_question int, p_choice int)
returns json language plpgsql security definer set search_path = public as $$
declare u users := _user(p_token); a attempts; lim int; q questions; el int; ok boolean; ch smallint := p_choice;
begin
  if u.id is null then return json_build_object('error','auth'); end if;
  select * into a from attempts where id = p_attempt and user_id = u.id for update;
  if not found then return json_build_object('error','محاولة غير موجودة'); end if;
  if a.status = 'done' or a.served_at is null or a.q_order[a.current_idx + 1] <> p_question then return json_build_object('error','stale'); end if;
  select time_limit into lim from competitions where id = a.competition_id;
  el := (extract(epoch from now() - a.served_at) * 1000)::int;
  if el > lim * 1000 + 2000 or ch is null or ch not between 0 and 3 then ch := null; end if;
  select * into q from questions where id = p_question;
  ok := ch is not null and ch = q.correct;
  insert into answers(attempt_id, question_id, choice, is_correct, ms) values (a.id, p_question, ch, ok, least(el, lim * 1000)) on conflict do nothing;
  update attempts set current_idx = current_idx + 1, served_at = null, score = score + case when ok then 1 else 0 end,
    total_ms = total_ms + least(el, lim * 1000) where id = a.id returning * into a;
  if a.current_idx >= array_length(a.q_order,1) then
    update attempts set status = 'done', finished_at = now() where id = a.id;
  end if;
  return json_build_object('is_correct', ok, 'correct', q.correct, 'score', a.score, 'finished', a.current_idx >= array_length(a.q_order,1));
end $$;

create or replace function comp_leaderboard(p_token uuid, p_comp int) returns json
language plpgsql security definer set search_path = public as $$
declare u users := _user(p_token); c competitions;
begin
  if u.id is null then return json_build_object('error','auth'); end if;
  select * into c from competitions where id = p_comp;
  if not found or not _visible(c, u) then return json_build_object('error','غير متاح'); end if;
  return json_build_object('title', c.title, 'rows', (select coalesce(json_agg(r), '[]') from (
    select rank() over (order by a.score desc, a.total_ms asc) as rank, us.name, us.stage, us.subject, a.score,
      array_length(a.q_order,1) as total, a.total_ms, us.id = u.id as me
    from attempts a join users us on us.id = a.user_id
    where a.competition_id = p_comp and a.status = 'done' order by a.score desc, a.total_ms asc limit 10) r));
end $$;

create or replace function my_review(p_token uuid, p_attempt uuid) returns json
language plpgsql security definer set search_path = public as $$
declare u users := _user(p_token); a attempts; c competitions;
begin
  if u.id is null then return json_build_object('error','auth'); end if;
  select * into a from attempts where id = p_attempt and user_id = u.id;
  if not found or a.status <> 'done' then return json_build_object('error','غير متاح'); end if;
  select * into c from competitions where id = a.competition_id;
  if c.status <> 'closed' then return json_build_object('error','تُتاح مراجعة الإجابات بعد إغلاق المسابقة'); end if;
  return json_build_object('title', c.title, 'items', (select coalesce(json_agg(json_build_object(
      'body', q.body, 'options', q.options, 'correct', q.correct, 'choice', n.choice, 'ok', n.is_correct, 'ms', n.ms) order by n.answered_at), '[]')
    from answers n join questions q on q.id = n.question_id where n.attempt_id = a.id));
end $$;

-- ---------- الإدارة ----------
create or replace function _admin(p_token uuid) returns users
language sql security definer set search_path = public stable as $$
  select * from _user(p_token) where role = 'admin';
$$;

create or replace function admin_overview(p_token uuid) returns json
language plpgsql security definer set search_path = public as $$
declare u users := _admin(p_token);
begin
  if u.id is null then return json_build_object('error','auth'); end if;
  return json_build_object(
    'kpi', json_build_object(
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
      select c.id, c.title, c.status, c.stage_target, c.created_at, _available(c) as available,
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
end $$;

create or replace function admin_competition(p_token uuid, p_id int) returns json
language plpgsql security definer set search_path = public as $$
declare u users := _admin(p_token);
begin
  if u.id is null then return json_build_object('error','auth'); end if;
  return json_build_object(
    'competition', (select row_to_json(c) from competitions c where id = p_id),
    'questions', (select coalesce(json_agg(q order by q.sort, q.id), '[]') from (select id, body, options, correct, sort, active from questions where competition_id = p_id) q),
    'attempts', (select coalesce(json_agg(x), '[]') from (
      select a.id, us.name, us.login as phone, us.stage, us.subject, a.status, a.score, array_length(a.q_order,1) total, a.total_ms,
        a.current_idx, a.started_at, a.finished_at,
        (select coalesce(json_agg(json_build_object('q', n.question_id, 'c', n.choice, 'ok', n.is_correct, 'ms', n.ms) order by n.answered_at), '[]')
          from answers n where n.attempt_id = a.id) answers
      from attempts a join users us on us.id = a.user_id where a.competition_id = p_id
      order by (a.status = 'done') desc, a.score desc, a.total_ms asc) x));
end $$;

create or replace function admin_save_competition(p_token uuid, p_id int, p_title text, p_description text, p_stage text,
  p_time_limit int, p_max int, p_status text, p_starts timestamptz, p_ends timestamptz)
returns json language plpgsql security definer set search_path = public as $$
declare u users := _admin(p_token); nid int;
begin
  if u.id is null then return json_build_object('error','auth'); end if;
  if length(trim(coalesce(p_title,''))) = 0 then return json_build_object('error','اكتب عنوان المسابقة'); end if;
  if coalesce(p_stage,'') not in ('الكل','المتوسطة','الثانوية') then return json_build_object('error','اختر الفئة المستهدفة'); end if;
  if p_time_limit is null or p_time_limit not between 10 and 600 then return json_build_object('error','مدة السؤال بين 10 و600 ثانية'); end if;
  if p_max is null or p_max not between 1 and 100 then return json_build_object('error','عدد الأسئلة بين 1 و100'); end if;
  if p_status not in ('draft','open','closed') then return json_build_object('error','حالة غير صحيحة'); end if;
  if p_starts is not null and p_ends is not null and p_ends <= p_starts then return json_build_object('error','موعد الانتهاء يجب أن يكون بعد موعد البدء'); end if;
  if p_id is null then
    insert into competitions(title, description, stage_target, time_limit, max_questions, status, starts_at, ends_at)
    values (trim(p_title), coalesce(trim(p_description),''), p_stage, p_time_limit, p_max, p_status, p_starts, p_ends) returning id into nid;
  else
    update competitions set title = trim(p_title), description = coalesce(trim(p_description),''), stage_target = p_stage,
      time_limit = p_time_limit, max_questions = p_max, status = p_status, starts_at = p_starts, ends_at = p_ends
    where id = p_id returning id into nid;
  end if;
  return json_build_object('id', nid);
end $$;

create or replace function admin_delete_competition(p_token uuid, p_id int) returns json
language plpgsql security definer set search_path = public as $$
begin
  if (_admin(p_token)).id is null then return json_build_object('error','auth'); end if;
  delete from competitions where id = p_id;
  return json_build_object('deleted', true);
end $$;

create or replace function admin_save_question(p_token uuid, p_id int, p_comp int, p_body text, p_options text[], p_correct int, p_active boolean)
returns json language plpgsql security definer set search_path = public as $$
declare nid int;
begin
  if (_admin(p_token)).id is null then return json_build_object('error','auth'); end if;
  if length(trim(coalesce(p_body,''))) = 0 or coalesce(array_length(p_options,1),0) <> 4
     or exists (select 1 from unnest(p_options) o where length(trim(coalesce(o,''))) = 0) or p_correct is null or p_correct not between 0 and 3 then
    return json_build_object('error','أكمل نص السؤال والخيارات الأربعة وحدّد الإجابة الصحيحة');
  end if;
  if p_id is null then
    if not exists (select 1 from competitions where id = p_comp) then return json_build_object('error','المسابقة غير موجودة'); end if;
    insert into questions(competition_id, body, options, correct, active, sort)
    values (p_comp, trim(p_body), p_options, p_correct, coalesce(p_active,true), (select coalesce(max(sort),0)+1 from questions where competition_id = p_comp))
    returning id into nid;
  else
    update questions set body = trim(p_body), options = p_options, correct = p_correct, active = coalesce(p_active, active)
    where id = p_id returning id into nid;
  end if;
  return json_build_object('id', nid);
end $$;

create or replace function admin_delete_question(p_token uuid, p_id int) returns json
language plpgsql security definer set search_path = public as $$
begin
  if (_admin(p_token)).id is null then return json_build_object('error','auth'); end if;
  if exists (select 1 from answers where question_id = p_id) then
    update questions set active = false where id = p_id;
    return json_build_object('archived', true);
  end if;
  delete from questions where id = p_id;
  return json_build_object('deleted', true);
end $$;

create or replace function admin_delete_attempt(p_token uuid, p_id uuid) returns json
language plpgsql security definer set search_path = public as $$
begin
  if (_admin(p_token)).id is null then return json_build_object('error','auth'); end if;
  delete from attempts where id = p_id;
  return json_build_object('deleted', true);
end $$;

create or replace function admin_teachers(p_token uuid) returns json
language plpgsql security definer set search_path = public as $$
begin
  if (_admin(p_token)).id is null then return json_build_object('error','auth'); end if;
  return (select coalesce(json_agg(x order by x.created_at desc), '[]') from (
    select us.id, us.name, us.login as phone, us.role, us.stage, us.subject, us.active, us.created_at, us.last_login,
      count(a.id) filter (where a.status = 'done') comps,
      coalesce(sum(a.score) filter (where a.status = 'done'), 0) correct,
      round(avg(a.score * 100.0 / nullif(array_length(a.q_order,1),0)) filter (where a.status = 'done')) avg_pct
    from users us left join attempts a on a.user_id = us.id group by us.id) x);
end $$;

create or replace function admin_all_results(p_token uuid) returns json
language plpgsql security definer set search_path = public as $$
begin
  if (_admin(p_token)).id is null then return json_build_object('error','auth'); end if;
  return (select coalesce(json_agg(x), '[]') from (
    select c.title, us.name, us.login as phone, us.stage, us.subject, a.status, a.score, array_length(a.q_order,1) total, a.total_ms,
      case when a.status = 'done' then _rank(a.id) end as rank, a.started_at, a.finished_at
    from attempts a join users us on us.id = a.user_id join competitions c on c.id = a.competition_id
    order by c.id desc, a.score desc, a.total_ms) x);
end $$;

create or replace function admin_update_user(p_token uuid, p_user uuid, p_active boolean, p_role text, p_new_password text)
returns json language plpgsql security definer set search_path = public, extensions as $$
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
end $$;

create or replace function admin_create_user(p_token uuid, p_name text, p_login text, p_password text, p_role text, p_stage text, p_subject text)
returns json language plpgsql security definer set search_path = public, extensions as $$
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
end $$;

-- ---------- الصلاحيات ----------
revoke execute on all functions in schema public from public, anon, authenticated;
grant execute on function
  signup(text,text,text,text,text), login(text,text), logout(uuid), me(uuid),
  update_profile(uuid,text,text,text), change_password(uuid,text,text),
  teacher_home(uuid), start_attempt(uuid,int), next_question(uuid,uuid), submit_answer(uuid,uuid,int,int),
  comp_leaderboard(uuid,int), my_review(uuid,uuid),
  admin_overview(uuid), admin_competition(uuid,int), admin_save_competition(uuid,int,text,text,text,int,int,text,timestamptz,timestamptz),
  admin_delete_competition(uuid,int), admin_save_question(uuid,int,int,text,text[],int,boolean), admin_delete_question(uuid,int),
  admin_delete_attempt(uuid,uuid), admin_teachers(uuid), admin_all_results(uuid),
  admin_update_user(uuid,uuid,boolean,text,text), admin_create_user(uuid,text,text,text,text,text,text)
to anon, authenticated;

-- ---------- بيانات أولية (عند إنشاء قاعدة جديدة) ----------
-- insert into users(name, login, pass_hash, role)
-- values ('إدارة المسابقات', 'admin', extensions.crypt('ضع_كلمة_مرور_قوية', extensions.gen_salt('bf')), 'admin');

-- ---------- الإصدار 3: إتاحة إعادة المحاولة من الإدارة مع حفظ السجل ----------
create table if not exists attempt_resets (
  id serial primary key,
  competition_id int references competitions(id) on delete cascade,
  user_id uuid references users(id) on delete cascade,
  old_score int, old_total int, old_total_ms int, old_status text,
  reset_by uuid references users(id) on delete set null,
  reset_at timestamptz not null default now()
);
alter table attempt_resets enable row level security;
revoke all on attempt_resets from anon, authenticated;

create or replace function admin_allow_retake(p_token uuid, p_attempt uuid) returns json
language plpgsql security definer set search_path = public as $$
declare me users := _admin(p_token); a attempts;
begin
  if me.id is null then return json_build_object('error','auth'); end if;
  select * into a from attempts where id = p_attempt;
  if not found then return json_build_object('error','المحاولة غير موجودة'); end if;
  insert into attempt_resets(competition_id, user_id, old_score, old_total, old_total_ms, old_status, reset_by)
  values (a.competition_id, a.user_id, a.score, array_length(a.q_order,1), a.total_ms, a.status, me.id);
  delete from attempts where id = p_attempt;
  return json_build_object('ok', true);
end $$;
revoke execute on function admin_allow_retake(uuid,uuid) from public, anon, authenticated;
grant execute on function admin_allow_retake(uuid,uuid) to anon, authenticated;
-- (admin_competition يعيد أيضاً الحقل resets: عدد مرات الإتاحة لكل مشارك)

-- ---------- الإصدار 4: الترتيب بالإجابات الصحيحة ثم الأسبق في إنهاء المسابقة ----------
-- _rank و comp_leaderboard و admin_competition و admin_all_results صارت ترتّب:
--   order by score desc, finished_at asc

-- ---------- الإصدار 5 و6 ----------
-- password_requests: طلبات/إشعارات استعادة كلمة المرور (pending | auto | done | dismissed)
-- users.must_change: يُطلب من المعلم تغيير كلمة المرور المؤقتة عند الدخول
-- request_password_reset: عند تطابق الجوال والاسم تصبح كلمة المرور رقم الجوال ويُسجَّل إشعار للإدارة
-- teacher_leaderboards: أول 10 في كل مسابقة ظاهرة للمعلم

-- ---------- الإصدار 8: إعادة التصحيح والتعديل اليدوي ----------
-- answers.override: null = تصحيح آلي، true/false = تعديل يدوي من الإدارة
-- answer_overrides: سجل كل تعديل يدوي (المحاولة، السؤال، القيمة القديمة والجديدة، المسؤول، الوقت)
-- admin_save_question: عند تغيير الإجابة الصحيحة يُعاد تصحيح كل الإجابات وتُحدَّث الدرجات (مع احترام التعديل اليدوي)
-- admin_set_answer(token, attempt, question, true|false|null)

-- ===================== v9: أنواع المسابقات =====================
-- mcq اختيار من متعدد | tf صح أم خطأ السريع | scramble رتّب الحروف | memory اختبر ذاكرتك
-- questions.options: mcq أربعة خيارات، tf [صح،خطأ]، scramble [الكلمة] والتلميح في body، memory [البطاقة المطابقة] والأولى في body
-- questions_options_check: بين 1 و4 خيارات
-- v9: أنواع مسابقات جديدة: صح أم خطأ السريع، رتّب الحروف، اختبر ذاكرتك
alter table competitions add column if not exists kind text not null default 'mcq';
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'competitions_kind_chk') then
    alter table competitions add constraint competitions_kind_chk check (kind in ('mcq','tf','scramble','memory'));
  end if;
end $$;
alter table attempts add column if not exists board jsonb;
alter table attempts add column if not exists mem_open int;
alter table attempts add column if not exists moves int not null default 0;
alter table answers add column if not exists text_answer text;

-- توحيد الكلمة العربية للمقارنة: بلا تشكيل ولا مسافات ولا تطويل، وتوحيد الألف والياء والتاء المربوطة
create or replace function _norm_word(p text) returns text language sql immutable as $$
  select translate(regexp_replace(coalesce(p,''), '[\sـً-ٰٟ]', '', 'g'), 'أإآٱىة', 'اااايه');
$$;

-- نص وجه البطاقة في لعبة الذاكرة
create or replace function _mem_face(p_attempt attempts, p_pos int) returns text
language sql stable security definer set search_path = public as $$
  select case when (p_attempt.board -> p_pos ->> 1)::int = 0 then q.body else q.options[1] end
  from questions q where q.id = (p_attempt.board -> p_pos ->> 0)::int;
$$;

drop function if exists admin_save_competition(uuid, int, text, text, text, int, int, text, timestamptz, timestamptz);
create or replace function admin_save_competition(p_token uuid, p_id int, p_title text, p_description text, p_stage text,
  p_time_limit int, p_max int, p_status text, p_starts timestamptz, p_ends timestamptz, p_kind text default 'mcq')
returns json language plpgsql security definer set search_path = public as $$
declare u users := _admin(p_token); nid int; k text := coalesce(p_kind,'mcq'); oldk text;
begin
  if u.id is null then return json_build_object('error','auth'); end if;
  if length(trim(coalesce(p_title,''))) = 0 then return json_build_object('error','اكتب عنوان المسابقة'); end if;
  if k not in ('mcq','tf','scramble','memory') then return json_build_object('error','اختر نوع المسابقة'); end if;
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
end $$;

create or replace function admin_save_question(p_token uuid, p_id int, p_comp int, p_body text, p_options text[], p_correct int, p_active boolean)
returns json language plpgsql security definer set search_path = public as $$
declare nid int; old_correct smallint; n int := 0; a uuid; k text; cid int := p_comp; opts text[] := p_options; cor int := p_correct; w text;
begin
  if (_admin(p_token)).id is null then return json_build_object('error','auth'); end if;
  if p_id is not null then select competition_id into cid from questions where id = p_id; end if;
  select kind into k from competitions where id = cid;
  if k is null then return json_build_object('error','المسابقة غير موجودة'); end if;
  if length(trim(coalesce(p_body,''))) = 0 then
    return json_build_object('error', case k when 'scramble' then 'اكتب التلميح' when 'memory' then 'اكتب نص البطاقة الأولى' when 'tf' then 'اكتب العبارة' else 'اكتب نص السؤال' end);
  end if;
  if k = 'mcq' then
    if coalesce(array_length(opts,1),0) <> 4 or exists (select 1 from unnest(opts) o where length(trim(coalesce(o,''))) = 0) or cor is null or cor not between 0 and 3 then
      return json_build_object('error','أكمل نص السؤال والخيارات الأربعة وحدّد الإجابة الصحيحة');
    end if;
  elsif k = 'tf' then
    if cor is null or cor not between 0 and 1 then return json_build_object('error','حدّد هل العبارة صحيحة أم خاطئة'); end if;
    opts := array['صح','خطأ'];
  elsif k = 'scramble' then
    w := trim(coalesce(opts[1],''));
    if length(_norm_word(w)) not between 2 and 14 then return json_build_object('error','الكلمة من حرفين إلى 14 حرفاً'); end if;
    if w ~ '\s' then return json_build_object('error','اكتب كلمة واحدة بلا مسافات'); end if;
    opts := array[w]; cor := 0;
  else -- memory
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
end $$;

create or replace function start_attempt(p_token uuid, p_comp int)
returns json language plpgsql security definer set search_path = public as $$
declare u users := _user(p_token); c competitions; a attempts; ord int[]; brd jsonb;
begin
  if u.id is null then return json_build_object('error','auth'); end if;
  select * into c from competitions where id = p_comp;
  if not found or not _visible(c, u) then return json_build_object('error','المسابقة غير متاحة'); end if;
  select * into a from attempts where competition_id = p_comp and user_id = u.id;
  if found then return json_build_object('attempt_id', a.id, 'status', a.status); end if;
  if not _available(c) then return json_build_object('error','المسابقة غير مفتوحة حالياً'); end if;
  select array_agg(id) into ord from (select id from questions where competition_id = p_comp and active order by random() limit c.max_questions) q;
  if ord is null or (c.kind = 'memory' and array_length(ord,1) < 2) then return json_build_object('error','لم تُضف أسئلة لهذه المسابقة بعد'); end if;
  if c.kind = 'memory' then
    select jsonb_agg(jsonb_build_array(qid, side) order by random()) into brd
    from unnest(ord) qid cross join (values (0),(1)) s(side);
  end if;
  insert into attempts(competition_id, user_id, q_order, board) values (p_comp, u.id, ord, brd) returning * into a;
  return json_build_object('attempt_id', a.id, 'status', a.status);
end $$;

create or replace function next_question(p_token uuid, p_attempt uuid)
returns json language plpgsql security definer set search_path = public as $$
declare u users := _user(p_token); a attempts; c competitions; lim int; q questions; el int; lt text[]; w text; i int;
begin
  if u.id is null then return json_build_object('error','auth'); end if;
  select * into a from attempts where id = p_attempt and user_id = u.id for update;
  if not found then return json_build_object('error','محاولة غير موجودة'); end if;
  select * into c from competitions where id = a.competition_id;
  lim := c.time_limit;

  -- لعبة الذاكرة: الوقت للعبة كاملة
  if c.kind = 'memory' then
    if a.status <> 'done' and a.served_at is not null then
      el := (extract(epoch from now() - a.served_at) * 1000)::int;
      if el >= lim * 1000 + 2000 then
        insert into answers(attempt_id, question_id, choice, is_correct, ms)
        select a.id, x, null, false, lim * 1000 from unnest(a.q_order) x
        where not exists (select 1 from answers n where n.attempt_id = a.id and n.question_id = x);
        update attempts set status = 'done', finished_at = now(), served_at = null, mem_open = null, total_ms = lim * 1000,
          current_idx = array_length(q_order,1) where id = a.id returning * into a;
      end if;
    end if;
    if a.status = 'done' then
      return json_build_object('done', true, 'kind', c.kind, 'score', a.score, 'total', array_length(a.q_order,1), 'total_ms', a.total_ms,
        'moves', a.moves, 'rank', _rank(a.id), 'competition_id', c.id, 'title', c.title);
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
    if a.status = 'done' or a.current_idx >= array_length(a.q_order,1) then
      if a.status <> 'done' then
        update attempts set status = 'done', finished_at = now(), served_at = null where id = a.id returning * into a;
      end if;
      return json_build_object('done', true, 'kind', c.kind, 'score', a.score, 'total', array_length(a.q_order,1), 'total_ms', a.total_ms,
        'rank', _rank(a.id), 'competition_id', c.id, 'title', c.title);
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
    'id', q.id, 'body', q.body, 'options', case when c.kind = 'scramble' then null else to_json(q.options) end, 'letters', lt, 'score', a.score,
    'remaining_ms', greatest(0, lim * 1000 - (extract(epoch from now() - a.served_at) * 1000)::int));
end $$;

create or replace function submit_answer(p_token uuid, p_attempt uuid, p_question int, p_choice int)
returns json language plpgsql security definer set search_path = public as $$
declare u users := _user(p_token); a attempts; c competitions; lim int; q questions; el int; ok boolean; ch smallint := p_choice; mx int;
begin
  if u.id is null then return json_build_object('error','auth'); end if;
  select * into a from attempts where id = p_attempt and user_id = u.id for update;
  if not found then return json_build_object('error','محاولة غير موجودة'); end if;
  select * into c from competitions where id = a.competition_id;
  if c.kind not in ('mcq','tf') then return json_build_object('error','stale'); end if;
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
end $$;

-- رتّب الحروف: يُقارَن الجواب على الخادم
create or replace function submit_word(p_token uuid, p_attempt uuid, p_question int, p_word text)
returns json language plpgsql security definer set search_path = public as $$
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
end $$;

-- اختبر ذاكرتك: قلب بطاقة (الخادم وحده يعرف مكان البطاقات)
create or replace function memory_flip(p_token uuid, p_attempt uuid, p_pos int)
returns json language plpgsql security definer set search_path = public as $$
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
end $$;

create or replace function teacher_home(p_token uuid) returns json
language plpgsql security definer set search_path = public as $$
declare u users := _user(p_token);
begin
  if u.id is null then return json_build_object('error','auth'); end if;
  return json_build_object(
    'user', _user_json(u),
    'stats', (select json_build_object(
        'done', count(*) filter (where a.status = 'done'),
        'avg_pct', round(avg(case when a.status = 'done' then a.score * 100.0 / nullif(array_length(a.q_order,1),0) end)),
        'correct', coalesce(sum(a.score) filter (where a.status = 'done'), 0),
        'best_rank', min(_rank(a.id)) filter (where a.status = 'done'))
      from attempts a where a.user_id = u.id),
    'competitions', (select coalesce(json_agg(x order by x.sortkey, x.created_at desc), '[]') from (
      select c.id, c.title, c.description, c.stage_target, c.time_limit, c.status, c.starts_at, c.ends_at, c.created_at, c.kind,
        _available(c) as available,
        least(c.max_questions, (select count(*) from questions q where q.competition_id = c.id and q.active)) as q_count,
        (select count(*) from attempts a where a.competition_id = c.id and a.status = 'done') as participants,
        (select json_build_object('id', a.id, 'status', a.status, 'score', a.score, 'total', array_length(a.q_order,1),
                 'total_ms', a.total_ms, 'moves', a.moves, 'finished_at', a.finished_at, 'rank', case when a.status = 'done' then _rank(a.id) end)
           from attempts a where a.competition_id = c.id and a.user_id = u.id) as my,
        case when _available(c) then 0 else 1 end as sortkey
      from competitions c where _visible(c, u)) x));
end $$;

create or replace function my_review(p_token uuid, p_attempt uuid) returns json
language plpgsql security definer set search_path = public as $$
declare u users := _user(p_token); a attempts; c competitions;
begin
  if u.id is null then return json_build_object('error','auth'); end if;
  select * into a from attempts where id = p_attempt and user_id = u.id;
  if not found or a.status <> 'done' then return json_build_object('error','غير متاح'); end if;
  select * into c from competitions where id = a.competition_id;
  if c.status <> 'closed' then return json_build_object('error','تُتاح مراجعة الإجابات بعد إغلاق المسابقة'); end if;
  return json_build_object('title', c.title, 'kind', c.kind, 'moves', a.moves, 'items', (select coalesce(json_agg(json_build_object(
      'body', q.body, 'options', q.options, 'correct', q.correct, 'choice', n.choice, 'ok', n.is_correct, 'ms', n.ms, 'text', n.text_answer) order by n.answered_at), '[]')
    from answers n join questions q on q.id = n.question_id where n.attempt_id = a.id));
end $$;

create or replace function admin_competition(p_token uuid, p_id int) returns json
language plpgsql security definer set search_path = public as $$
declare u users := _admin(p_token);
begin
  if u.id is null then return json_build_object('error','auth'); end if;
  return json_build_object(
    'competition', (select row_to_json(c) from competitions c where id = p_id),
    'questions', (select coalesce(json_agg(q order by q.sort, q.id), '[]') from (select id, body, options, correct, sort, active from questions where competition_id = p_id) q),
    'attempts', (select coalesce(json_agg(x), '[]') from (
      select a.id, us.name, us.login as phone, us.stage, us.subject, a.status, a.score, array_length(a.q_order,1) total, a.total_ms, a.moves,
        a.current_idx, a.started_at, a.finished_at,
        (select count(*) from attempt_resets r where r.competition_id = p_id and r.user_id = a.user_id) as resets,
        (select coalesce(json_agg(json_build_object('q', n.question_id, 'c', n.choice, 'ok', n.is_correct, 'ms', n.ms, 'ov', n.override, 't', n.text_answer) order by n.answered_at), '[]')
          from answers n where n.attempt_id = a.id) answers
      from attempts a join users us on us.id = a.user_id where a.competition_id = p_id
      order by (a.status = 'done') desc, a.score desc, a.finished_at asc nulls last) x));
end $$;

revoke all on function _norm_word(text), _mem_face(attempts, int) from public, anon, authenticated;
grant execute on function admin_save_competition(uuid, int, text, text, text, int, int, text, timestamptz, timestamptz, text),
  submit_word(uuid, uuid, int, text), memory_flip(uuid, uuid, int) to anon, authenticated;

-- إضافة نوع المسابقة إلى لوحة المعلومات
do $$ begin
  execute replace(pg_get_functiondef('public.admin_overview'::regproc), 'select c.id, c.title, c.status,', 'select c.id, c.title, c.kind, c.status,');
end $$;

-- v10: admin_set_status(token, id, open|closed) زر فتح المسابقة وإنهائها؛ عند الفتح يُلغى موعد انتهاء مضى

-- v11: _peer/_srank الترتيب داخل مرحلة المعلم (معلم المرحلتين يُحسب ضمن كل مرحلة ويرى الجميع)
-- teacher_home/comp_leaderboard/teacher_leaderboards/next_question تعرض ترتيب المرحلة؛ admin_stage_board(token, stage) أول 10 والفائزون بالألقاب

-- v12: أنواع guess (خمّن المعلم) وorder (رتّب الخطوات)؛ جدول fun_facts؛ users.dept و_dept_guess و_dept_board (تحدي الأقسام: 70% متوسط + 30% مشاركة)
-- دوال: submit_fun_fact, delete_fun_fact, admin_fun_facts, admin_fact_status, admin_generate_guess, submit_order, admin_set_dept؛ start_attempt يستبعد معلومة المعلم نفسه

-- v13: questions.explain (شرح الإجابة يظهر في مراجعة المعلم بعد الإغلاق)؛ نُقلت «مسابقة الإدارة الصفية وإدارة المواقف مع الطلاب» (30 سؤالاً، 20 ثانية) كمسودة

-- v15: جدول feedback (أفكار المعلمين وملاحظاتهم) + submit_feedback, admin_feedback, admin_feedback_update؛ teacher_home.feedback؛ admin_overview.feedback_new

-- v16: attempts.preview + حالة preview (trigger يحوّل done إلى preview فلا تدخل في الترتيب)؛ admin_preview_start(token, comp) تعمل حتى على المسودة وتحذف المعاينة السابقة

-- v19: submit_answer/submit_word/submit_order تعيد saved فقط (لا تكشف الصحيح)؛ next_question لا يرسل الدرجة أثناء الحل؛ comp_answer_key للمسابقات المغلقة؛ التحدي الثاني 25 ثانية وخيارات متوازنة الطول

-- v20: submit_* تعيد is_correct والدرجة دون كشف الخيار الصحيح؛ next_question يعيد marks (صح/خطأ بترتيب ظهور الأسئلة) عند الانتهاء

-- v22: submit_answer/word/order تعيد الإجابة الصحيحة بعد الإجابة لإظهارها بالأخضر عند الخطأ

-- v23: admin_comp_top(token, comp, stage) لوحة صدارة الإدارة للتحدي الجاري
