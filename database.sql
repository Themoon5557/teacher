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
