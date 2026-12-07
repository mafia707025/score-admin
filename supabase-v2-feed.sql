-- ============================================================================
-- MuRex v2.0 — Community Feed (supabase-v2-feed.sql)
-- Run AFTER supabase-setup.sql and supabase-notifications.sql.
-- Idempotent: safe to re-run (IF NOT EXISTS / OR REPLACE / DROP IF EXISTS).
-- Apply in Supabase Dashboard -> SQL Editor. NO deploy needed for this file
-- itself; the users-site feed components call these RPCs.
--
-- WHAT THIS ADDS
--   * posts — 10 types: text, code, project_update, question, tutorial,
--     job, event, poll, link, media. Drafts + hidden (moderation) states.
--     Denormalised counters (reactions/comments/saves) kept by triggers,
--     plus a tsvector search_vector for PostgreSQL FTS (later search).
--   * post_comments — nested replies (one reply level: a reply's parent
--     must itself be a top-level comment). Soft delete keeps threads intact.
--   * post_reactions — ONE reaction per user per post, enforced by a
--     unique index (post_id, user_id). Types: like, love, celebrate,
--     insightful, support.
--   * post_saves — bookmarks, one row per user per post (unique index).
--   * user_follows — follow graph, cannot follow yourself (check).
--   * RPCs: create_post, update_post, delete_post, get_post, get_feed
--     (cursor pagination), add_comment, edit_comment, delete_comment,
--     get_comments, toggle_reaction, toggle_save, list_my_saves,
--     follow_user, unfollow_user, is_following.
--   * Auto notifications (only if _murex_notify exists): a comment on
--     your post, and a new follower — both via the existing helper.
--   * XP hook: _murex_xp_award() is a STUB ONLY. It does nothing today.
--     The XP module (supabase-v2-xp.sql) will replace its body with the
--     real xp_ledger insert. Feed RPCs call it in exception-safe blocks,
--     so it can never break a post/comment/reaction.
--
-- WHAT THIS DOES NOT DO
--   * ZERO money code. The frozen coins/store/cashout/exchange/balance
--     system is untouched — no table, no RPC, no trigger here touches it.
--   * No full XP system (no xp_ledger, no levels, no badges) — stub only.
--   * No poll voting table yet (poll options are stored as jsonb on the
--     post; one-vote-per-user needs a post_poll_votes table — follow-up).
--   * No reports/moderation admin RPCs (reports module will add them).
--   * No fan-out "your followee posted" notifications yet (cost decision
--     for later — fan-out on every post can get expensive).
--
-- ZERO-COST NOTE (v2.0 §36): free tier only. All reads are paginated
-- (cursor on feed, limit on comments/saves); counters avoid per-row
-- counting; indexes on every hot path; Realtime only on posts +
-- post_comments; no polling, no external calls, no new dependencies.
-- ============================================================================

create extension if not exists pgcrypto;

-- 1. Tables ---------------------------------------------------------------------

create table if not exists public.posts (
  id uuid primary key default gen_random_uuid(),
  author_id uuid not null references auth.users(id) on delete cascade,
  post_type text not null default 'text'
    check (post_type in (
      'text', 'code', 'project_update', 'question', 'tutorial',
      'job', 'event', 'poll', 'link', 'media'
    )),
  status text not null default 'published'
    check (status in ('published', 'draft', 'hidden')),
  title text not null default '',
  body text not null default '',
  code_lang text,
  code text,
  link_url text,
  media_url text,
  poll_options jsonb, -- [{ "id": "a", "text": "..." }] — 2..6 options, poll type only
  tags text[] not null default '{}',
  reactions_count integer not null default 0,
  comments_count integer not null default 0,
  saves_count integer not null default 0,
  search_vector tsvector,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

comment on table public.posts is 'MuRex v2.0 community feed posts (10 types). Money system NOT involved.';

create table if not exists public.post_comments (
  id uuid primary key default gen_random_uuid(),
  post_id uuid not null references public.posts(id) on delete cascade,
  author_id uuid not null references auth.users(id) on delete cascade,
  parent_id uuid references public.post_comments(id) on delete cascade,
  body text not null default '',
  is_deleted boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

comment on table public.post_comments is 'Comments + one level of nested replies. Soft delete keeps threads intact.';

create table if not exists public.post_reactions (
  id uuid primary key default gen_random_uuid(),
  post_id uuid not null references public.posts(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  reaction text not null default 'like'
    check (reaction in ('like', 'love', 'celebrate', 'insightful', 'support')),
  created_at timestamptz not null default now(),
  unique (post_id, user_id)
);

comment on table public.post_reactions is 'ONE reaction per user per post (unique index enforces it server-side).';

create table if not exists public.post_saves (
  id uuid primary key default gen_random_uuid(),
  post_id uuid not null references public.posts(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  unique (post_id, user_id)
);

create table if not exists public.user_follows (
  id uuid primary key default gen_random_uuid(),
  follower_id uuid not null references auth.users(id) on delete cascade,
  following_id uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  unique (follower_id, following_id),
  check (follower_id <> following_id)
);

-- 2. Indexes ----------------------------------------------------------------------

create index if not exists idx_posts_feed
  on public.posts(status, created_at desc, id desc);
create index if not exists idx_posts_author_created
  on public.posts(author_id, created_at desc);
create index if not exists idx_posts_type_created
  on public.posts(post_type, created_at desc);
create index if not exists idx_posts_tags
  on public.posts using gin (tags);
create index if not exists idx_posts_search
  on public.posts using gin (search_vector);

create index if not exists idx_comments_post_created
  on public.post_comments(post_id, created_at asc);
create index if not exists idx_comments_parent
  on public.post_comments(parent_id, created_at asc);

create index if not exists idx_reactions_post
  on public.post_reactions(post_id);
create index if not exists idx_reactions_user
  on public.post_reactions(user_id, created_at desc);

create index if not exists idx_saves_user_created
  on public.post_saves(user_id, created_at desc);
create index if not exists idx_saves_post
  on public.post_saves(post_id);

create index if not exists idx_follows_follower
  on public.user_follows(follower_id, created_at desc);
create index if not exists idx_follows_following
  on public.user_follows(following_id, created_at desc);

-- 3. RLS --------------------------------------------------------------------------

alter table public.posts enable row level security;
alter table public.post_comments enable row level security;
alter table public.post_reactions enable row level security;
alter table public.post_saves enable row level security;
alter table public.user_follows enable row level security;

-- posts: anyone can read published posts; authors also read their own
-- drafts/hidden posts. Writes are author-only.
drop policy if exists "posts_public_read" on public.posts;
create policy "posts_public_read" on public.posts
  for select to anon, authenticated
  using (status = 'published' or author_id = auth.uid());
drop policy if exists "posts_author_insert" on public.posts;
create policy "posts_author_insert" on public.posts
  for insert to authenticated
  with check (author_id = auth.uid());
drop policy if exists "posts_author_update" on public.posts;
create policy "posts_author_update" on public.posts
  for update to authenticated
  using (author_id = auth.uid())
  with check (author_id = auth.uid());
drop policy if exists "posts_author_delete" on public.posts;
create policy "posts_author_delete" on public.posts
  for delete to authenticated
  using (author_id = auth.uid());

-- comments: readable when their post is readable (published, or own post).
drop policy if exists "comments_read" on public.post_comments;
create policy "comments_read" on public.post_comments
  for select to anon, authenticated
  using (exists (
    select 1 from public.posts p
     where p.id = post_id
       and (p.status = 'published' or p.author_id = auth.uid())
  ));
drop policy if exists "comments_author_insert" on public.post_comments;
create policy "comments_author_insert" on public.post_comments
  for insert to authenticated
  with check (author_id = auth.uid());
drop policy if exists "comments_author_update" on public.post_comments;
create policy "comments_author_update" on public.post_comments
  for update to authenticated
  using (author_id = auth.uid())
  with check (author_id = auth.uid());
drop policy if exists "comments_author_delete" on public.post_comments;
create policy "comments_author_delete" on public.post_comments
  for delete to authenticated
  using (author_id = auth.uid());

-- reactions: readable when their post is readable. One row per user, own only.
drop policy if exists "reactions_read" on public.post_reactions;
create policy "reactions_read" on public.post_reactions
  for select to anon, authenticated
  using (exists (
    select 1 from public.posts p
     where p.id = post_id
       and (p.status = 'published' or p.author_id = auth.uid())
  ));
drop policy if exists "reactions_own_insert" on public.post_reactions;
create policy "reactions_own_insert" on public.post_reactions
  for insert to authenticated
  with check (user_id = auth.uid());
drop policy if exists "reactions_own_update" on public.post_reactions;
create policy "reactions_own_update" on public.post_reactions
  for update to authenticated
  using (user_id = auth.uid())
  with check (user_id = auth.uid());
drop policy if exists "reactions_own_delete" on public.post_reactions;
create policy "reactions_own_delete" on public.post_reactions
  for delete to authenticated
  using (user_id = auth.uid());

-- saves: private. Only the owner ever sees their own rows.
drop policy if exists "saves_own_all" on public.post_saves;
create policy "saves_own_all" on public.post_saves
  for all to authenticated
  using (user_id = auth.uid())
  with check (user_id = auth.uid());

-- follows: public read (follow lists are part of a community profile),
-- but a row can only be created/deleted by the follower themself.
drop policy if exists "follows_public_read" on public.user_follows;
create policy "follows_public_read" on public.user_follows
  for select to anon, authenticated using (true);
drop policy if exists "follows_own_insert" on public.user_follows;
create policy "follows_own_insert" on public.user_follows
  for insert to authenticated
  with check (follower_id = auth.uid());
drop policy if exists "follows_own_delete" on public.user_follows;
create policy "follows_own_delete" on public.user_follows
  for delete to authenticated
  using (follower_id = auth.uid());

-- 4. Internal helpers ---------------------------------------------------------------

-- XP hook — STUB ONLY. The XP module (supabase-v2-xp.sql) replaces this
-- body with the real xp_ledger insert. Until then it does nothing, and
-- feed RPCs call it inside exception-safe blocks so it can never break
-- a post, comment or reaction. Amounts/rules are decided by XP, not here.
create or replace function public._murex_xp_award(
  p_user_id uuid,
  p_action text,
  p_source_type text,
  p_source_id uuid
)
returns void
language plpgsql security definer set search_path = public as $$
begin
  -- STUB: no xp_ledger yet. Replaced by the XP module.
  return;
end;
$$;

-- Keep search_vector in sync (simple config — always available. The
-- search module may switch to 'arabic' after verifying that config
-- exists on this project's Postgres version).
create or replace function public._murex_feed_search_vector()
returns trigger
language plpgsql as $$
begin
  NEW.search_vector :=
    to_tsvector('simple', coalesce(NEW.title, '') || ' ' || coalesce(NEW.body, ''));
  return NEW;
end;
$$;

drop trigger if exists trg_posts_search_vector on public.posts;
create trigger trg_posts_search_vector
  before insert or update of title, body on public.posts
  for each row execute function public._murex_feed_search_vector();

-- updated_at — only when real content changes (counter bumps from the
-- triggers below must NOT touch updated_at).
create or replace function public._murex_feed_touch_updated_at()
returns trigger
language plpgsql as $$
begin
  NEW.updated_at := now();
  return NEW;
end;
$$;

drop trigger if exists trg_posts_touch on public.posts;
create trigger trg_posts_touch
  before update of title, body, code, code_lang, link_url, media_url,
    poll_options, tags, status, post_type on public.posts
  for each row execute function public._murex_feed_touch_updated_at();

drop trigger if exists trg_comments_touch on public.post_comments;
create trigger trg_comments_touch
  before update of body, is_deleted on public.post_comments
  for each row execute function public._murex_feed_touch_updated_at();

-- Counters ----------------------------------------------------------------------
create or replace function public._murex_feed_reaction_count()
returns trigger
language plpgsql as $$
begin
  if TG_OP = 'INSERT' then
    update public.posts
       set reactions_count = reactions_count + 1
     where id = NEW.post_id;
    return NEW;
  elsif TG_OP = 'DELETE' then
    update public.posts
       set reactions_count = greatest(0, reactions_count - 1)
     where id = OLD.post_id;
    return OLD;
  end if;
  return null;
end;
$$;

drop trigger if exists trg_reactions_count on public.post_reactions;
create trigger trg_reactions_count
  after insert or delete on public.post_reactions
  for each row execute function public._murex_feed_reaction_count();

create or replace function public._murex_feed_comment_count()
returns trigger
language plpgsql as $$
begin
  if TG_OP = 'INSERT' then
    if not NEW.is_deleted then
      update public.posts
         set comments_count = comments_count + 1
       where id = NEW.post_id;
    end if;
    return NEW;
  elsif TG_OP = 'UPDATE' then
    if OLD.is_deleted is distinct from NEW.is_deleted then
      update public.posts
         set comments_count = greatest(0, comments_count
           + case when NEW.is_deleted then -1 else 1 end)
       where id = NEW.post_id;
    end if;
    return NEW;
  elsif TG_OP = 'DELETE' then
    if not OLD.is_deleted then
      update public.posts
         set comments_count = greatest(0, comments_count - 1)
       where id = OLD.post_id;
    end if;
    return OLD;
  end if;
  return null;
end;
$$;

drop trigger if exists trg_comments_count on public.post_comments;
create trigger trg_comments_count
  after insert or update or delete on public.post_comments
  for each row execute function public._murex_feed_comment_count();

create or replace function public._murex_feed_save_count()
returns trigger
language plpgsql as $$
begin
  if TG_OP = 'INSERT' then
    update public.posts
       set saves_count = saves_count + 1
     where id = NEW.post_id;
    return NEW;
  elsif TG_OP = 'DELETE' then
    update public.posts
       set saves_count = greatest(0, saves_count - 1)
     where id = OLD.post_id;
    return OLD;
  end if;
  return null;
end;
$$;

drop trigger if exists trg_saves_count on public.post_saves;
create trigger trg_saves_count
  after insert or delete on public.post_saves
  for each row execute function public._murex_feed_save_count();

-- 5. Notifications (best-effort, only if the helper from
--    supabase-notifications.sql exists) -------------------------------------------

create or replace function public._murex_feed_notify_comment()
returns trigger
language plpgsql security definer set search_path = public as $$
declare
  v_author uuid;
  v_title text;
begin
  if to_regprocedure('public._murex_notify(uuid, text, text, text)') is null then
    return NEW;
  end if;
  select author_id into v_author from public.posts where id = NEW.post_id;
  if v_author is not null and v_author <> NEW.author_id then
    v_title := 'تعليق جديد على منشورك';
    perform public._murex_notify(
      v_author,
      v_title,
      left(NEW.body, 120),
      'feed_comment'
    );
  end if;
  return NEW;
end;
$$;

drop trigger if exists trg_feed_notify_comment on public.post_comments;
create trigger trg_feed_notify_comment
  after insert on public.post_comments
  for each row execute function public._murex_feed_notify_comment();

create or replace function public._murex_feed_notify_follow()
returns trigger
language plpgsql security definer set search_path = public as $$
declare
  v_name text;
begin
  if to_regprocedure('public._murex_notify(uuid, text, text, text)') is null then
    return NEW;
  end if;
  select coalesce(nullif(full_name, ''), user_code)
    into v_name from public.user_profiles where id = NEW.follower_id;
  perform public._murex_notify(
    NEW.following_id,
    'حد جديد تابعك',
    coalesce(v_name, 'مستخدم جديد') || ' بقى يتابعك على MuRex.',
    'feed_follow'
  );
  return NEW;
end;
$$;

drop trigger if exists trg_feed_notify_follow on public.user_follows;
create trigger trg_feed_notify_follow
  after insert on public.user_follows
  for each row execute function public._murex_feed_notify_follow();

-- 6. Validation helper ------------------------------------------------------------

create or replace function public._murex_feed_check_post(
  p_type text,
  p_title text,
  p_body text,
  p_link_url text,
  p_media_url text,
  p_poll_options jsonb,
  p_tags text[]
)
returns void
language plpgsql as $$
declare
  v_opt jsonb;
  v_n integer;
begin
  if p_type not in (
    'text', 'code', 'project_update', 'question', 'tutorial',
    'job', 'event', 'poll', 'link', 'media'
  ) then
    raise exception 'نوع المنشور غير صحيح';
  end if;
  if char_length(btrim(coalesce(p_title, ''))) > 200 then
    raise exception 'العنوان طويل — أقصى حاجة 200 حرف';
  end if;
  if char_length(coalesce(p_body, '')) > 10000 then
    raise exception 'نص المنشور طويل — أقصى حاجة 10000 حرف';
  end if;
  if p_type = 'link' and coalesce(p_link_url, '') !~ '^https?://' then
    raise exception 'حط لينك صحيح يبدأ بـ http';
  end if;
  if p_type = 'media' and coalesce(p_media_url, '') = '' then
    raise exception 'منشور الوسائط لازم يكون فيه صورة أو ملف';
  end if;
  if p_type = 'poll' then
    if p_poll_options is null or jsonb_typeof(p_poll_options) <> 'array' then
      raise exception 'الاستطلاع لازم يكون فيه خيارات';
    end if;
    v_n := jsonb_array_length(p_poll_options);
    if v_n < 2 or v_n > 6 then
      raise exception 'الاستطلاع لازم يكون من خيارين لـ 6 خيارات';
    end if;
    for v_opt in select * from jsonb_array_elements(p_poll_options) loop
      if v_opt ->> 'text' is null
         or char_length(btrim(v_opt ->> 'text')) = 0
         or char_length(v_opt ->> 'text') > 100 then
        raise exception 'كل خيار في الاستطلاع لازم يكون نص من حرف لـ 100 حرف';
      end if;
    end loop;
  end if;
  if p_type <> 'poll' and p_poll_options is not null then
    raise exception 'الخيارات دي للاستطلاعات بس';
  end if;
  if p_tags is not null and array_length(p_tags, 1) > 5 then
    raise exception 'أقصى عدد للوسوم 5';
  end if;
  if p_type in ('text', 'code', 'question', 'tutorial', 'project_update', 'job', 'event')
     and char_length(btrim(coalesce(p_body, ''))) = 0
     and char_length(btrim(coalesce(p_title, ''))) = 0 then
    raise exception 'اكتب عنوان أو نص للمنشور';
  end if;
end;
$$;

-- 7. Post RPCs ----------------------------------------------------------------------

create or replace function public.create_post(
  p_type text,
  p_title text default '',
  p_body text default '',
  p_code_lang text default null,
  p_code text default null,
  p_link_url text default null,
  p_media_url text default null,
  p_poll_options jsonb default null,
  p_tags text[] default '{}',
  p_status text default 'published'
)
returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_id uuid;
begin
  if auth.uid() is null then
    raise exception 'لازم تسجّل دخول أولاً';
  end if;
  if p_status not in ('published', 'draft') then
    raise exception 'حالة المنشور غير صحيحة';
  end if;
  perform public._murex_feed_check_post(
    p_type, p_title, p_body, p_link_url, p_media_url, p_poll_options, p_tags
  );
  insert into public.posts(
    author_id, post_type, status, title, body,
    code_lang, code, link_url, media_url, poll_options, tags
  ) values (
    auth.uid(), p_type, p_status,
    btrim(coalesce(p_title, '')), coalesce(p_body, ''),
    nullif(btrim(coalesce(p_code_lang, '')), ''),
    nullif(p_code, ''),
    nullif(btrim(coalesce(p_link_url, '')), ''),
    nullif(btrim(coalesce(p_media_url, '')), ''),
    case when p_type = 'poll' then p_poll_options else null end,
    coalesce(p_tags, '{}')
  ) returning id into v_id;

  begin
    perform public._murex_xp_award(auth.uid(), 'post_created', 'post', v_id);
  exception when others then null;
  end;

  return v_id;
end;
$$;

create or replace function public.update_post(
  p_post_id uuid,
  p_title text default null,
  p_body text default null,
  p_code_lang text default null,
  p_code text default null,
  p_link_url text default null,
  p_media_url text default null,
  p_poll_options jsonb default null,
  p_tags text[] default null,
  p_status text default null
)
returns void
language plpgsql security definer set search_path = public as $$
declare
  v_post public.posts%rowtype;
begin
  if auth.uid() is null then
    raise exception 'لازم تسجّل دخول أولاً';
  end if;
  select * into v_post from public.posts where id = p_post_id;
  if not found then
    raise exception 'المنشور مش موجود';
  end if;
  if v_post.author_id <> auth.uid() then
    raise exception 'مش مسموح — المنشور ده مش بتاعك';
  end if;
  if p_status is not null and p_status not in ('published', 'draft', 'hidden') then
    raise exception 'حالة المنشور غير صحيحة';
  end if;
  perform public._murex_feed_check_post(
    v_post.post_type,
    coalesce(p_title, v_post.title),
    coalesce(p_body, v_post.body),
    coalesce(p_link_url, v_post.link_url),
    coalesce(p_media_url, v_post.media_url),
    case when p_poll_options is null then v_post.poll_options else p_poll_options end,
    coalesce(p_tags, v_post.tags)
  );
  update public.posts
     set title = coalesce(p_title, title),
         body = coalesce(p_body, body),
         code_lang = coalesce(p_code_lang, code_lang),
         code = coalesce(p_code, code),
         link_url = coalesce(p_link_url, link_url),
         media_url = coalesce(p_media_url, media_url),
         poll_options = case when p_poll_options is null then poll_options else p_poll_options end,
         tags = coalesce(p_tags, tags),
         status = coalesce(p_status, status)
   where id = p_post_id;
end;
$$;

create or replace function public.delete_post(p_post_id uuid)
returns void
language plpgsql security definer set search_path = public as $$
declare
  v_author uuid;
begin
  if auth.uid() is null then
    raise exception 'لازم تسجّل دخول أولاً';
  end if;
  select author_id into v_author from public.posts where id = p_post_id;
  if v_author is null then
    raise exception 'المنشور مش موجود';
  end if;
  if v_author <> auth.uid() then
    raise exception 'مش مسموح — المنشور ده مش بتاعك';
  end if;
  delete from public.posts where id = p_post_id;
end;
$$;

-- 8. Feed reads ---------------------------------------------------------------------

-- One shared shape for post reads (feed list + single post).
create or replace function public.get_feed(
  p_limit integer default 20,
  p_cursor timestamptz default null,
  p_cursor_id uuid default null,
  p_filter text default 'all', -- 'all' | 'following' | 'mine'
  p_type text default null
)
returns table (
  id uuid,
  author_id uuid,
  author_name text,
  author_code text,
  post_type text,
  title text,
  body text,
  code_lang text,
  code text,
  link_url text,
  media_url text,
  poll_options jsonb,
  tags text[],
  status text,
  reactions_count integer,
  comments_count integer,
  saves_count integer,
  my_reaction text,
  is_saved boolean,
  is_following_author boolean,
  created_at timestamptz,
  updated_at timestamptz
)
language sql security definer set search_path = public as $$
  select
    p.id, p.author_id,
    coalesce(nullif(up.full_name, ''), up.user_code),
    up.user_code,
    p.post_type, p.title, p.body, p.code_lang, p.code,
    p.link_url, p.media_url, p.poll_options, p.tags, p.status,
    p.reactions_count, p.comments_count, p.saves_count,
    r.reaction,
    (s.id is not null),
    (f.id is not null),
    p.created_at, p.updated_at
  from public.posts p
  join public.user_profiles up on up.id = p.author_id
  left join public.post_reactions r
    on r.post_id = p.id and r.user_id = auth.uid()
  left join public.post_saves s
    on s.post_id = p.id and s.user_id = auth.uid()
  left join public.user_follows f
    on f.follower_id = auth.uid() and f.following_id = p.author_id
  where
    -- visibility: published for everyone, own drafts for the author
    (p.status = 'published' or p.author_id = auth.uid())
    -- cursor (keyset) pagination: newest first
    and (p_cursor is null
         or (p.created_at, p.id) < (p_cursor, p_cursor_id))
    -- filter
    and (p_filter is null or p_filter = 'all'
         or (p_filter = 'following'
             and exists (select 1 from public.user_follows uf
                          where uf.follower_id = auth.uid()
                            and uf.following_id = p.author_id))
         or (p_filter = 'mine' and p.author_id = auth.uid()))
    and (p_type is null or p.post_type = p_type)
  order by p.created_at desc, p.id desc
  limit greatest(1, least(coalesce(p_limit, 20), 50));
$$;

create or replace function public.get_post(p_post_id uuid)
returns table (
  id uuid,
  author_id uuid,
  author_name text,
  author_code text,
  post_type text,
  title text,
  body text,
  code_lang text,
  code text,
  link_url text,
  media_url text,
  poll_options jsonb,
  tags text[],
  status text,
  reactions_count integer,
  comments_count integer,
  saves_count integer,
  my_reaction text,
  is_saved boolean,
  is_following_author boolean,
  created_at timestamptz,
  updated_at timestamptz
)
language sql security definer set search_path = public as $$
  select
    p.id, p.author_id,
    coalesce(nullif(up.full_name, ''), up.user_code),
    up.user_code,
    p.post_type, p.title, p.body, p.code_lang, p.code,
    p.link_url, p.media_url, p.poll_options, p.tags, p.status,
    p.reactions_count, p.comments_count, p.saves_count,
    r.reaction,
    (s.id is not null),
    (f.id is not null),
    p.created_at, p.updated_at
  from public.posts p
  join public.user_profiles up on up.id = p.author_id
  left join public.post_reactions r
    on r.post_id = p.id and r.user_id = auth.uid()
  left join public.post_saves s
    on s.post_id = p.id and s.user_id = auth.uid()
  left join public.user_follows f
    on f.follower_id = auth.uid() and f.following_id = p.author_id
  where p.id = p_post_id
    and (p.status = 'published' or p.author_id = auth.uid());
$$;

-- 9. Comment RPCs -------------------------------------------------------------------

create or replace function public.add_comment(
  p_post_id uuid,
  p_body text,
  p_parent_id uuid default null
)
returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_id uuid;
  v_status text;
  v_parent_post uuid;
  v_parent_parent uuid;
begin
  if auth.uid() is null then
    raise exception 'لازم تسجّل دخول أولاً';
  end if;
  if char_length(btrim(coalesce(p_body, ''))) = 0 then
    raise exception 'اكتب التعليق الأول';
  end if;
  if char_length(p_body) > 5000 then
    raise exception 'التعليق طويل — أقصى حاجة 5000 حرف';
  end if;
  select status into v_status from public.posts where id = p_post_id;
  if v_status is null then
    raise exception 'المنشور مش موجود';
  end if;
  if v_status <> 'published' then
    raise exception 'ماينفعش تعلّق على منشور مش منشور';
  end if;
  if p_parent_id is not null then
    select post_id, parent_id into v_parent_post, v_parent_parent
      from public.post_comments where id = p_parent_id;
    if v_parent_post is null or v_parent_post <> p_post_id then
      raise exception 'الرد ده مش من نفس المنشور';
    end if;
    if v_parent_parent is not null then
      raise exception 'الردود مستوى واحد بس — ماينفعش رد على رد';
    end if;
  end if;
  insert into public.post_comments(post_id, author_id, parent_id, body)
  values (p_post_id, auth.uid(), p_parent_id, btrim(p_body))
  returning id into v_id;

  begin
    perform public._murex_xp_award(auth.uid(), 'comment_created', 'comment', v_id);
  exception when others then null;
  end;

  return v_id;
end;
$$;

create or replace function public.edit_comment(
  p_comment_id uuid,
  p_body text
)
returns void
language plpgsql security definer set search_path = public as $$
declare
  v_author uuid;
  v_deleted boolean;
begin
  if auth.uid() is null then
    raise exception 'لازم تسجّل دخول أولاً';
  end if;
  if char_length(btrim(coalesce(p_body, ''))) = 0 then
    raise exception 'اكتب التعليق الأول';
  end if;
  if char_length(p_body) > 5000 then
    raise exception 'التعليق طويل — أقصى حاجة 5000 حرف';
  end if;
  select author_id, is_deleted into v_author, v_deleted
    from public.post_comments where id = p_comment_id;
  if v_author is null then
    raise exception 'التعليق مش موجود';
  end if;
  if v_author <> auth.uid() then
    raise exception 'مش مسموح — التعليق ده مش بتاعك';
  end if;
  if v_deleted then
    raise exception 'التعليق ده اتمسح';
  end if;
  update public.post_comments
     set body = btrim(p_body)
   where id = p_comment_id;
end;
$$;

-- Soft delete: keeps the thread shape, hides the text.
create or replace function public.delete_comment(p_comment_id uuid)
returns void
language plpgsql security definer set search_path = public as $$
declare
  v_author uuid;
begin
  if auth.uid() is null then
    raise exception 'لازم تسجّل دخول أولاً';
  end if;
  select author_id into v_author
    from public.post_comments where id = p_comment_id;
  if v_author is null then
    raise exception 'التعليق مش موجود';
  end if;
  if v_author <> auth.uid() then
    raise exception 'مش مسموح — التعليق ده مش بتاعك';
  end if;
  update public.post_comments
     set is_deleted = true, body = ''
   where id = p_comment_id;
end;
$$;

create or replace function public.get_comments(
  p_post_id uuid,
  p_limit integer default 50,
  p_offset integer default 0
)
returns table (
  id uuid,
  post_id uuid,
  parent_id uuid,
  author_id uuid,
  author_name text,
  author_code text,
  body text,
  is_deleted boolean,
  created_at timestamptz,
  updated_at timestamptz
)
language sql security definer set search_path = public as $$
  select
    c.id, c.post_id, c.parent_id, c.author_id,
    coalesce(nullif(up.full_name, ''), up.user_code),
    up.user_code,
    c.body, c.is_deleted, c.created_at, c.updated_at
  from public.post_comments c
  join public.user_profiles up on up.id = c.author_id
  where c.post_id = p_post_id
    and exists (
      select 1 from public.posts p
       where p.id = c.post_id
         and (p.status = 'published' or p.author_id = auth.uid())
    )
  order by c.created_at asc
  limit greatest(1, least(coalesce(p_limit, 50), 100))
  offset greatest(0, coalesce(p_offset, 0));
$$;

-- 10. Reaction / save RPCs -----------------------------------------------------------

-- One reaction per user per post: same reaction again removes it,
-- a different one replaces it. Returns 'added' | 'removed' | 'changed'.
create or replace function public.toggle_reaction(
  p_post_id uuid,
  p_reaction text
)
returns text
language plpgsql security definer set search_path = public as $$
declare
  v_existing text;
  v_status text;
  v_author uuid;
begin
  if auth.uid() is null then
    raise exception 'لازم تسجّل دخول أولاً';
  end if;
  if p_reaction not in ('like', 'love', 'celebrate', 'insightful', 'support') then
    raise exception 'نوع التفاعل غير صحيح';
  end if;
  select status, author_id into v_status, v_author
    from public.posts where id = p_post_id;
  if v_status is null then
    raise exception 'المنشور مش موجود';
  end if;
  if v_status <> 'published' and v_author <> auth.uid() then
    raise exception 'المنشور مش موجود';
  end if;

  select reaction into v_existing
    from public.post_reactions
   where post_id = p_post_id and user_id = auth.uid();

  if v_existing is null then
    insert into public.post_reactions(post_id, user_id, reaction)
    values (p_post_id, auth.uid(), p_reaction);
    begin
      perform public._murex_xp_award(auth.uid(), 'reaction_added', 'post', p_post_id);
    exception when others then null;
    end;
    return 'added';
  elsif v_existing = p_reaction then
    delete from public.post_reactions
     where post_id = p_post_id and user_id = auth.uid();
    return 'removed';
  else
    update public.post_reactions
       set reaction = p_reaction
     where post_id = p_post_id and user_id = auth.uid();
    return 'changed';
  end if;
end;
$$;

create or replace function public.toggle_save(p_post_id uuid)
returns boolean
language plpgsql security definer set search_path = public as $$
declare
  v_exists boolean;
  v_status text;
  v_author uuid;
begin
  if auth.uid() is null then
    raise exception 'لازم تسجّل دخول أولاً';
  end if;
  select status, author_id into v_status, v_author
    from public.posts where id = p_post_id;
  if v_status is null then
    raise exception 'المنشور مش موجود';
  end if;
  if v_status <> 'published' and v_author <> auth.uid() then
    raise exception 'المنشور مش موجود';
  end if;

  select exists (
    select 1 from public.post_saves
     where post_id = p_post_id and user_id = auth.uid()
  ) into v_exists;

  if v_exists then
    delete from public.post_saves
     where post_id = p_post_id and user_id = auth.uid();
    return false;
  else
    insert into public.post_saves(post_id, user_id)
    values (p_post_id, auth.uid());
    return true;
  end if;
end;
$$;

create or replace function public.list_my_saves(
  p_limit integer default 20,
  p_offset integer default 0
)
returns table (
  id uuid,
  author_id uuid,
  author_name text,
  author_code text,
  post_type text,
  title text,
  body text,
  code_lang text,
  code text,
  link_url text,
  media_url text,
  poll_options jsonb,
  tags text[],
  reactions_count integer,
  comments_count integer,
  saves_count integer,
  saved_at timestamptz,
  created_at timestamptz
)
language sql security definer set search_path = public as $$
  select
    p.id, p.author_id,
    coalesce(nullif(up.full_name, ''), up.user_code),
    up.user_code,
    p.post_type, p.title, p.body, p.code_lang, p.code,
    p.link_url, p.media_url, p.poll_options, p.tags,
    p.reactions_count, p.comments_count, p.saves_count,
    s.created_at, p.created_at
  from public.post_saves s
  join public.posts p on p.id = s.post_id
  join public.user_profiles up on up.id = p.author_id
  where s.user_id = auth.uid()
    and (p.status = 'published' or p.author_id = auth.uid())
  order by s.created_at desc
  limit greatest(1, least(coalesce(p_limit, 20), 50))
  offset greatest(0, coalesce(p_offset, 0));
$$;

-- 11. Follow RPCs ---------------------------------------------------------------------

create or replace function public.follow_user(p_user_id uuid)
returns boolean
language plpgsql security definer set search_path = public as $$
declare
  v_exists boolean;
begin
  if auth.uid() is null then
    raise exception 'لازم تسجّل دخول أولاً';
  end if;
  if p_user_id = auth.uid() then
    raise exception 'ماينفعش تتابع نفسك';
  end if;
  if not exists (select 1 from public.user_profiles where id = p_user_id) then
    raise exception 'المستخدم مش موجود';
  end if;
  select exists (
    select 1 from public.user_follows
     where follower_id = auth.uid() and following_id = p_user_id
  ) into v_exists;
  if v_exists then
    return false; -- already following
  end if;
  insert into public.user_follows(follower_id, following_id)
  values (auth.uid(), p_user_id);
  return true;
end;
$$;

create or replace function public.unfollow_user(p_user_id uuid)
returns boolean
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then
    raise exception 'لازم تسجّل دخول أولاً';
  end if;
  delete from public.user_follows
   where follower_id = auth.uid() and following_id = p_user_id;
  return not exists (
    select 1 from public.user_follows
     where follower_id = auth.uid() and following_id = p_user_id
  );
end;
$$;

create or replace function public.is_following(p_user_id uuid)
returns boolean
language sql security definer set search_path = public as $$
  select exists (
    select 1 from public.user_follows
     where follower_id = auth.uid() and following_id = p_user_id
  );
$$;

-- 12. Grants ----------------------------------------------------------------------------

revoke all on function public._murex_xp_award(uuid, text, text, uuid) from public;
revoke all on function public.create_post(text, text, text, text, text, text, text, jsonb, text[], text) from public;
revoke all on function public.update_post(uuid, text, text, text, text, text, text, jsonb, text[], text) from public;
revoke all on function public.delete_post(uuid) from public;
revoke all on function public.get_feed(integer, timestamptz, uuid, text, text) from public;
revoke all on function public.get_post(uuid) from public;
revoke all on function public.add_comment(uuid, text, uuid) from public;
revoke all on function public.edit_comment(uuid, text) from public;
revoke all on function public.delete_comment(uuid) from public;
revoke all on function public.get_comments(uuid, integer, integer) from public;
revoke all on function public.toggle_reaction(uuid, text) from public;
revoke all on function public.toggle_save(uuid) from public;
revoke all on function public.list_my_saves(integer, integer) from public;
revoke all on function public.follow_user(uuid) from public;
revoke all on function public.unfollow_user(uuid) from public;
revoke all on function public.is_following(uuid) from public;

grant execute on function public.create_post(text, text, text, text, text, text, text, jsonb, text[], text) to anon, authenticated;
grant execute on function public.update_post(uuid, text, text, text, text, text, text, jsonb, text[], text) to anon, authenticated;
grant execute on function public.delete_post(uuid) to anon, authenticated;
grant execute on function public.get_feed(integer, timestamptz, uuid, text, text) to anon, authenticated;
grant execute on function public.get_post(uuid) to anon, authenticated;
grant execute on function public.add_comment(uuid, text, uuid) to anon, authenticated;
grant execute on function public.edit_comment(uuid, text) to anon, authenticated;
grant execute on function public.delete_comment(uuid) to anon, authenticated;
grant execute on function public.get_comments(uuid, integer, integer) to anon, authenticated;
grant execute on function public.toggle_reaction(uuid, text) to anon, authenticated;
grant execute on function public.toggle_save(uuid) to anon, authenticated;
grant execute on function public.list_my_saves(integer, integer) to anon, authenticated;
grant execute on function public.follow_user(uuid) to anon, authenticated;
grant execute on function public.unfollow_user(uuid) to anon, authenticated;
grant execute on function public.is_following(uuid) to anon, authenticated;
-- _murex_xp_award stays internal: no grant (only other SECURITY DEFINER
-- functions call it; direct client calls are not needed).

-- 13. Realtime ----------------------------------------------------------------------------

do $$
begin
  begin alter publication supabase_realtime add table public.posts; exception when duplicate_object then null; end;
  begin alter publication supabase_realtime add table public.post_comments; exception when duplicate_object then null; end;
end $$;

-- ============================================================================
-- VERIFICATION (run with the ANON key, never the service key)
--   URL=https://uelswcyubvftqshewqyo.supabase.co
--   [ ] 1. get_feed() without login returns published posts only (no drafts).
--   [ ] 2. create_post without login raises 'لازم تسجّل دخول أولاً'.
--   [ ] 3. Logged in: create a 'text' post -> get_feed shows it with
--        author_name/author_code + zero counters.
--   [ ] 4. toggle_reaction twice with 'like' -> 'added' then 'removed';
--        a second user liking the same post keeps reactions_count = 1
--        per user (unique index: direct duplicate insert must fail).
--   [ ] 5. add_comment + reply (parent = top-level) works; replying to a
--        reply raises 'الردود مستوى واحد بس'.
--   [ ] 6. delete_comment soft-deletes (body empty, is_deleted true) and
--        comments_count drops by 1; the thread still lists the row.
--   [ ] 7. update_post by a different user raises 'مش مسموح'.
--   [ ] 8. follow_user(self) raises 'ماينفعش تتابع نفسك'; follow twice
--        returns true then false; get_feed(p_filter => 'following')
--        shows only followed authors' posts.
--   [ ] 9. Cursor pagination: get_feed(2) -> take last row's created_at
--        + id as cursor -> next page returns older posts only, no dupes.
--   [ ] 10. A comment on someone else's post creates a 'feed_comment'
--        notification for the post author (my_notifications).
-- ============================================================================
