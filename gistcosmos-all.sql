-- GistCosmos initial schema
-- Target: Supabase Postgres (requires the Supabase `auth` schema; the
-- `storage` section at the end is applied only when that schema exists).
-- This file has NOT been applied to any live project. See supabase/README.md.
--
-- Security model:
--   * Row Level Security is enabled on every table below.
--   * Anonymous/public reads are limited to published or explicitly public rows.
--   * Bookmarks are private to their owner.
--   * Newsletter rows are never publicly readable; unsubscribing happens
--     through a token-checked RPC (see unsubscribe_newsletter_by_token).
--   * Editorial writes require an admin/editor profile role, checked by the
--     helper functions in section 3.
--   * The service-role key bypasses RLS entirely. It must only ever be used
--     in server-side code (Route Handlers / Server Actions / scripts), never
--     shipped to the browser, and never prefixed with NEXT_PUBLIC_.

begin;

create extension if not exists pgcrypto;

-- ---------------------------------------------------------------------------
-- 1. Enums
-- ---------------------------------------------------------------------------

do $$ begin
  create type public.user_role as enum ('admin', 'editor', 'author', 'reader');
exception when duplicate_object then null; end $$;

do $$ begin
  create type public.article_status as enum ('draft', 'in_review', 'published', 'archived');
exception when duplicate_object then null; end $$;

do $$ begin
  create type public.page_status as enum ('draft', 'published', 'archived');
exception when duplicate_object then null; end $$;

do $$ begin
  create type public.newsletter_status as enum ('subscribed', 'unsubscribed', 'bounced', 'complained');
exception when duplicate_object then null; end $$;

do $$ begin
  create type public.ticker_source as enum ('editor_selected', 'breaking', 'manual');
exception when duplicate_object then null; end $$;

-- ---------------------------------------------------------------------------
-- 2. Tables
-- ---------------------------------------------------------------------------

-- One row per Supabase Auth user. `role` is the source of truth for access.
create table if not exists public.profiles (
  id          uuid primary key references auth.users (id) on delete cascade,
  email       text,
  display_name text,
  avatar_url  text,
  bio         text,
  role        public.user_role not null default 'reader',
  is_active   boolean not null default true,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

-- Public byline records. Kept separate from profiles so public reads never
-- expose profile emails or roles. Optionally linked to a login profile.
create table if not exists public.authors (
  id           uuid primary key default gen_random_uuid(),
  profile_id   uuid unique references public.profiles (id) on delete set null,
  slug         text not null unique check (slug ~ '^[a-z0-9]+(-[a-z0-9]+)*$'),
  display_name text not null,
  bio          text,
  avatar_url   text,
  social_links jsonb not null default '{}'::jsonb,
  is_active    boolean not null default true,
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now()
);

create table if not exists public.categories (
  id          uuid primary key default gen_random_uuid(),
  parent_id   uuid references public.categories (id) on delete set null,
  slug        text not null unique check (slug ~ '^[a-z0-9]+(-[a-z0-9]+)*$'),
  name        text not null,
  description text,
  sort_order  integer not null default 0,
  is_active   boolean not null default true,
  seo_title       text,
  seo_description text,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

create table if not exists public.tags (
  id          uuid primary key default gen_random_uuid(),
  slug        text not null unique check (slug ~ '^[a-z0-9]+(-[a-z0-9]+)*$'),
  name        text not null,
  description text,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

create table if not exists public.articles (
  id                  uuid primary key default gen_random_uuid(),
  slug                text not null unique check (slug ~ '^[a-z0-9]+(-[a-z0-9]+)*$'),
  title               text not null,
  subtitle            text,
  excerpt             text,
  body                text not null default '',
  cover_image_url     text,
  cover_image_alt     text,
  category_id         uuid references public.categories (id) on delete set null,
  author_id           uuid references public.authors (id) on delete set null,
  status              public.article_status not null default 'draft',
  is_featured         boolean not null default false,
  is_breaking         boolean not null default false,
  is_trending         boolean not null default false,
  published_at        timestamptz,
  reading_time_minutes integer check (reading_time_minutes is null or reading_time_minutes > 0),
  view_count          bigint not null default 0 check (view_count >= 0),
  -- Editorial provenance: where the story came from and whether it was checked.
  source_name         text,
  source_url          text,
  is_verified         boolean not null default false,
  seo_title           text,
  seo_description     text,
  canonical_url       text,
  og_image_url        text,
  created_by          uuid references public.profiles (id) on delete set null,
  updated_by          uuid references public.profiles (id) on delete set null,
  created_at          timestamptz not null default now(),
  updated_at          timestamptz not null default now(),
  check (status <> 'published' or published_at is not null)
);

create table if not exists public.article_tags (
  article_id uuid not null references public.articles (id) on delete cascade,
  tag_id     uuid not null references public.tags (id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (article_id, tag_id)
);

create table if not exists public.bookmarks (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid not null references public.profiles (id) on delete cascade,
  article_id uuid not null references public.articles (id) on delete cascade,
  created_at timestamptz not null default now(),
  unique (user_id, article_id)
);

-- unsubscribe_token is a per-subscriber secret used in email footer links.
-- It must never be returned to anonymous clients: there is no public SELECT
-- policy on this table, and clients must insert without requesting the row
-- back (no .select() after insert), or use subscribe_newsletter() below.
create table if not exists public.newsletter_subscribers (
  id                         uuid primary key default gen_random_uuid(),
  email                      text not null check (position('@' in email) > 1),
  status                     public.newsletter_status not null default 'subscribed',
  source                     text,
  unsubscribe_token          uuid not null unique default gen_random_uuid(),
  unsubscribe_token_created_at timestamptz not null default now(),
  subscribed_at              timestamptz not null default now(),
  confirmed_at               timestamptz,
  unsubscribed_at            timestamptz,
  metadata                   jsonb not null default '{}'::jsonb,
  created_at                 timestamptz not null default now(),
  updated_at                 timestamptz not null default now()
);
create unique index if not exists newsletter_subscribers_email_lower_key
  on public.newsletter_subscribers (lower(email));

-- Ad placements. Seeded disabled; nothing renders until an admin enables a
-- slot and (where applicable) pastes provider code server-side/admin-side.
create table if not exists public.advertisement_slots (
  id          uuid primary key default gen_random_uuid(),
  slot_key    text not null unique check (slot_key ~ '^[a-z0-9]+(_[a-z0-9]+)*$'),
  name        text not null,
  description text,
  placement   text,
  provider    text,
  ad_code     text,
  width       integer check (width is null or width > 0),
  height      integer check (height is null or height > 0),
  is_enabled  boolean not null default false,
  starts_at   timestamptz,
  ends_at     timestamptz,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  check (ends_at is null or starts_at is null or ends_at > starts_at)
);

-- Key/value settings. Only rows with is_public = true are readable by the
-- public site; everything else is admin-only. Never store secrets here.
create table if not exists public.site_settings (
  key         text primary key check (key ~ '^[a-z0-9]+(_[a-z0-9]+)*$'),
  value       jsonb not null default '{}'::jsonb,
  description text,
  is_public   boolean not null default false,
  updated_by  uuid references public.profiles (id) on delete set null,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

-- Metadata for files in the `media` Storage bucket (see section 7).
create table if not exists public.media_assets (
  id           uuid primary key default gen_random_uuid(),
  bucket       text not null default 'media',
  path         text not null,
  public_url   text,
  file_name    text,
  mime_type    text,
  size_bytes   bigint check (size_bytes is null or size_bytes >= 0),
  width        integer check (width is null or width > 0),
  height       integer check (height is null or height > 0),
  alt_text     text,
  caption      text,
  uploaded_by  uuid references public.profiles (id) on delete set null,
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now(),
  unique (bucket, path)
);

-- Append-only audit trail of editorial actions.
create table if not exists public.editorial_activity (
  id          uuid primary key default gen_random_uuid(),
  actor_id    uuid references public.profiles (id) on delete set null,
  article_id  uuid references public.articles (id) on delete set null,
  action      text not null,
  entity_type text,
  entity_id   uuid,
  details     jsonb not null default '{}'::jsonb,
  created_at  timestamptz not null default now()
);

-- Static and legal pages (About, Privacy, Terms, Contact, ...).
create table if not exists public.pages (
  id              uuid primary key default gen_random_uuid(),
  slug            text not null unique check (slug ~ '^[a-z0-9]+(-[a-z0-9]+)*$'),
  title           text not null,
  body            text not null default '',
  status          public.page_status not null default 'draft',
  is_legal        boolean not null default false,
  sort_order      integer not null default 0,
  seo_title       text,
  seo_description text,
  created_by      uuid references public.profiles (id) on delete set null,
  updated_by      uuid references public.profiles (id) on delete set null,
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now()
);

-- Headline ticker. Items are editor-selected by default; nothing is pulled
-- in automatically from articles unless an editor creates an item for it.
create table if not exists public.ticker_items (
  id          uuid primary key default gen_random_uuid(),
  headline    text not null,
  url         text,
  article_id  uuid references public.articles (id) on delete set null,
  source_type public.ticker_source not null default 'editor_selected',
  sort_order  integer not null default 0,
  is_active   boolean not null default false,
  starts_at   timestamptz,
  ends_at     timestamptz,
  created_by  uuid references public.profiles (id) on delete set null,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  check (ends_at is null or starts_at is null or ends_at > starts_at)
);

-- Indexes for the public read paths.
create index if not exists articles_published_idx
  on public.articles (published_at desc) where status = 'published';
create index if not exists articles_category_idx on public.articles (category_id);
create index if not exists articles_author_idx on public.articles (author_id);
create index if not exists articles_created_by_idx on public.articles (created_by);
create index if not exists article_tags_tag_idx on public.article_tags (tag_id);
create index if not exists bookmarks_user_idx on public.bookmarks (user_id, created_at desc);
create index if not exists editorial_activity_created_idx
  on public.editorial_activity (created_at desc);
create index if not exists ticker_items_active_idx
  on public.ticker_items (sort_order) where is_active;

-- ---------------------------------------------------------------------------
-- 3. Helper functions (role checks used by RLS policies)
--    SECURITY DEFINER so policy checks can read profiles without recursing
--    into the profiles policies. search_path is pinned for safety.
-- ---------------------------------------------------------------------------

create or replace function public.current_user_role()
returns public.user_role
language sql
stable
security definer
set search_path = public
as $$
  select role from public.profiles
  where id = auth.uid() and is_active;
$$;

create or replace function public.is_admin()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(public.current_user_role() = 'admin', false);
$$;

create or replace function public.is_editor_or_admin()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(public.current_user_role() in ('admin', 'editor'), false);
$$;

create or replace function public.is_staff()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(public.current_user_role() in ('admin', 'editor', 'author'), false);
$$;

-- ---------------------------------------------------------------------------
-- 4. Triggers: updated_at, profile provisioning, role protection
-- ---------------------------------------------------------------------------

create or replace function public.set_updated_at()
returns trigger
language plpgsql
as $$
begin
  new.updated_at = now();
  return new;
end;
$$;

do $$
declare t text;
begin
  foreach t in array array[
    'profiles','authors','categories','tags','articles',
    'newsletter_subscribers','advertisement_slots','site_settings',
    'media_assets','pages','ticker_items'
  ] loop
    execute format('drop trigger if exists set_updated_at on public.%I', t);
    execute format(
      'create trigger set_updated_at before update on public.%I
         for each row execute function public.set_updated_at()', t);
  end loop;
end $$;

-- Create a reader profile automatically for each new Auth user.
-- Promotion to author/editor/admin is a deliberate admin action only
-- (see docs/ADMIN_SETUP.md); signup metadata can never set the role.
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.profiles (id, email, display_name, role)
  values (
    new.id,
    new.email,
    coalesce(new.raw_user_meta_data ->> 'display_name', split_part(new.email, '@', 1)),
    'reader'
  )
  on conflict (id) do nothing;
  return new;
end;
$$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- Non-admins can never change their own role or reactivate themselves,
-- even though they may update their own profile row.
create or replace function public.protect_profile_role()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if (new.role is distinct from old.role or new.is_active is distinct from old.is_active)
     and not public.is_admin()
     and auth.role() <> 'service_role' then
    raise exception 'Only an admin can change profile role or active status';
  end if;
  return new;
end;
$$;

drop trigger if exists protect_profile_role on public.profiles;
create trigger protect_profile_role
  before update on public.profiles
  for each row execute function public.protect_profile_role();

-- ---------------------------------------------------------------------------
-- 5. Newsletter RPCs (token-safe; no public read of subscriber rows)
-- ---------------------------------------------------------------------------

-- Subscribe or re-subscribe an address. Returns nothing sensitive.
-- Re-subscribing rotates the unsubscribe token so old links stop working.
create or replace function public.subscribe_newsletter(p_email text, p_source text default null)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_email text := lower(trim(p_email));
begin
  if v_email is null or position('@' in v_email) <= 1 then
    raise exception 'Invalid email address';
  end if;
  insert into public.newsletter_subscribers (email, status, source)
  values (v_email, 'subscribed', p_source)
  on conflict (lower(email)) do update
    set status = 'subscribed',
        source = coalesce(excluded.source, public.newsletter_subscribers.source),
        unsubscribe_token = gen_random_uuid(),
        unsubscribe_token_created_at = now(),
        subscribed_at = now(),
        unsubscribed_at = null;
end;
$$;

-- Unsubscribe via the secret token from an email footer link.
-- Returns true only when a matching subscribed row was updated.
create or replace function public.unsubscribe_newsletter_by_token(p_token uuid)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  v_updated integer;
begin
  update public.newsletter_subscribers
     set status = 'unsubscribed',
         unsubscribed_at = now()
   where unsubscribe_token = p_token
     and status = 'subscribed';
  get diagnostics v_updated = row_count;
  return v_updated > 0;
end;
$$;

revoke all on function public.subscribe_newsletter(text, text) from public;
revoke all on function public.unsubscribe_newsletter_by_token(uuid) from public;
grant execute on function public.subscribe_newsletter(text, text) to anon, authenticated;
grant execute on function public.unsubscribe_newsletter_by_token(uuid) to anon, authenticated;

-- ---------------------------------------------------------------------------
-- 6. Row Level Security
-- ---------------------------------------------------------------------------

alter table public.profiles               enable row level security;
alter table public.authors                enable row level security;
alter table public.categories             enable row level security;
alter table public.tags                   enable row level security;
alter table public.articles               enable row level security;
alter table public.article_tags           enable row level security;
alter table public.bookmarks              enable row level security;
alter table public.newsletter_subscribers enable row level security;
alter table public.advertisement_slots    enable row level security;
alter table public.site_settings          enable row level security;
alter table public.media_assets           enable row level security;
alter table public.editorial_activity     enable row level security;
alter table public.pages                  enable row level security;
alter table public.ticker_items           enable row level security;

-- profiles: no public read (emails/roles stay private).
drop policy if exists "profiles_select_own_or_staff" on public.profiles;
create policy "profiles_select_own_or_staff" on public.profiles
  for select to authenticated
  using (id = auth.uid() or public.is_editor_or_admin());

drop policy if exists "profiles_insert_own" on public.profiles;
create policy "profiles_insert_own" on public.profiles
  for insert to authenticated
  with check (id = auth.uid() and role = 'reader');

drop policy if exists "profiles_update_own_or_admin" on public.profiles;
create policy "profiles_update_own_or_admin" on public.profiles
  for update to authenticated
  using (id = auth.uid() or public.is_admin())
  with check (id = auth.uid() or public.is_admin());
-- Role/active changes are additionally blocked by protect_profile_role.

drop policy if exists "profiles_delete_admin" on public.profiles;
create policy "profiles_delete_admin" on public.profiles
  for delete to authenticated
  using (public.is_admin());

-- authors: public bylines; editorial write.
drop policy if exists "authors_select_public" on public.authors;
create policy "authors_select_public" on public.authors
  for select to anon, authenticated
  using (is_active or public.is_editor_or_admin());

drop policy if exists "authors_write_editor_admin" on public.authors;
create policy "authors_write_editor_admin" on public.authors
  for all to authenticated
  using (public.is_editor_or_admin())
  with check (public.is_editor_or_admin());

-- categories / tags: public read; editorial write.
drop policy if exists "categories_select_public" on public.categories;
create policy "categories_select_public" on public.categories
  for select to anon, authenticated
  using (is_active or public.is_editor_or_admin());

drop policy if exists "categories_write_editor_admin" on public.categories;
create policy "categories_write_editor_admin" on public.categories
  for all to authenticated
  using (public.is_editor_or_admin())
  with check (public.is_editor_or_admin());

drop policy if exists "tags_select_public" on public.tags;
create policy "tags_select_public" on public.tags
  for select to anon, authenticated
  using (true);

drop policy if exists "tags_write_editor_admin" on public.tags;
create policy "tags_write_editor_admin" on public.tags
  for all to authenticated
  using (public.is_editor_or_admin())
  with check (public.is_editor_or_admin());

-- articles: public reads published-and-due only. Editors/admins manage all.
-- Authors may create and edit their own drafts/in-review pieces, never publish.
drop policy if exists "articles_select_public_or_staff" on public.articles;
create policy "articles_select_public_or_staff" on public.articles
  for select to anon, authenticated
  using (
    (status = 'published' and published_at is not null and published_at <= now())
    or public.is_editor_or_admin()
    or created_by = auth.uid()
  );

drop policy if exists "articles_insert_staff" on public.articles;
create policy "articles_insert_staff" on public.articles
  for insert to authenticated
  with check (
    public.is_editor_or_admin()
    or (
      public.current_user_role() = 'author'
      and created_by = auth.uid()
      and status in ('draft', 'in_review')
    )
  );

drop policy if exists "articles_update_staff" on public.articles;
create policy "articles_update_staff" on public.articles
  for update to authenticated
  using (
    public.is_editor_or_admin()
    or (created_by = auth.uid() and status in ('draft', 'in_review'))
  )
  with check (
    public.is_editor_or_admin()
    or (
      created_by = auth.uid()
      and public.current_user_role() = 'author'
      and status in ('draft', 'in_review')
    )
  );

drop policy if exists "articles_delete_editor_admin" on public.articles;
create policy "articles_delete_editor_admin" on public.articles
  for delete to authenticated
  using (public.is_editor_or_admin());

-- article_tags: visible when the article is publicly visible; staff write.
drop policy if exists "article_tags_select_public_or_staff" on public.article_tags;
create policy "article_tags_select_public_or_staff" on public.article_tags
  for select to anon, authenticated
  using (
    public.is_editor_or_admin()
    or exists (
      select 1 from public.articles a
      where a.id = article_tags.article_id
        and (
          (a.status = 'published' and a.published_at is not null and a.published_at <= now())
          or a.created_by = auth.uid()
        )
    )
  );

drop policy if exists "article_tags_write_staff" on public.article_tags;
create policy "article_tags_write_staff" on public.article_tags
  for all to authenticated
  using (
    public.is_editor_or_admin()
    or exists (
      select 1 from public.articles a
      where a.id = article_tags.article_id and a.created_by = auth.uid()
    )
  )
  with check (
    public.is_editor_or_admin()
    or exists (
      select 1 from public.articles a
      where a.id = article_tags.article_id and a.created_by = auth.uid()
    )
  );

-- bookmarks: strictly the owner's rows, authenticated only.
drop policy if exists "bookmarks_own" on public.bookmarks;
create policy "bookmarks_own" on public.bookmarks
  for all to authenticated
  using (user_id = auth.uid())
  with check (user_id = auth.uid());

-- newsletter_subscribers: insert-only for the public (no row returned),
-- full access for admins, read for editors. Prefer the RPCs in section 5.
drop policy if exists "newsletter_insert_public" on public.newsletter_subscribers;
create policy "newsletter_insert_public" on public.newsletter_subscribers
  for insert to anon, authenticated
  with check (status = 'subscribed');

drop policy if exists "newsletter_select_editor_admin" on public.newsletter_subscribers;
create policy "newsletter_select_editor_admin" on public.newsletter_subscribers
  for select to authenticated
  using (public.is_editor_or_admin());

drop policy if exists "newsletter_update_admin" on public.newsletter_subscribers;
create policy "newsletter_update_admin" on public.newsletter_subscribers
  for update to authenticated
  using (public.is_admin())
  with check (public.is_admin());

drop policy if exists "newsletter_delete_admin" on public.newsletter_subscribers;
create policy "newsletter_delete_admin" on public.newsletter_subscribers
  for delete to authenticated
  using (public.is_admin());

-- advertisement_slots: public sees only enabled, in-window slots.
drop policy if exists "ad_slots_select_public_or_staff" on public.advertisement_slots;
create policy "ad_slots_select_public_or_staff" on public.advertisement_slots
  for select to anon, authenticated
  using (
    public.is_editor_or_admin()
    or (
      is_enabled
      and (starts_at is null or starts_at <= now())
      and (ends_at is null or ends_at > now())
    )
  );

drop policy if exists "ad_slots_write_admin" on public.advertisement_slots;
create policy "ad_slots_write_admin" on public.advertisement_slots
  for all to authenticated
  using (public.is_admin())
  with check (public.is_admin());

-- site_settings: public rows only for the public; admins manage all.
drop policy if exists "site_settings_select_public_or_admin" on public.site_settings;
create policy "site_settings_select_public_or_admin" on public.site_settings
  for select to anon, authenticated
  using (is_public or public.is_admin());

drop policy if exists "site_settings_write_admin" on public.site_settings;
create policy "site_settings_write_admin" on public.site_settings
  for all to authenticated
  using (public.is_admin())
  with check (public.is_admin());

-- media_assets: public metadata read (files themselves are in the public
-- `media` bucket); editorial write.
drop policy if exists "media_assets_select_public" on public.media_assets;
create policy "media_assets_select_public" on public.media_assets
  for select to anon, authenticated
  using (true);

drop policy if exists "media_assets_write_editor_admin" on public.media_assets;
create policy "media_assets_write_editor_admin" on public.media_assets
  for all to authenticated
  using (public.is_editor_or_admin())
  with check (public.is_editor_or_admin());

-- editorial_activity: staff append their own entries; editors/admins read.
drop policy if exists "editorial_activity_select_editor_admin" on public.editorial_activity;
create policy "editorial_activity_select_editor_admin" on public.editorial_activity
  for select to authenticated
  using (public.is_editor_or_admin());

drop policy if exists "editorial_activity_insert_staff" on public.editorial_activity;
create policy "editorial_activity_insert_staff" on public.editorial_activity
  for insert to authenticated
  with check (actor_id = auth.uid() and public.is_staff());

drop policy if exists "editorial_activity_delete_admin" on public.editorial_activity;
create policy "editorial_activity_delete_admin" on public.editorial_activity
  for delete to authenticated
  using (public.is_admin());
-- No UPDATE policy: the audit trail is append-only.

-- pages: public reads published only; editorial write.
drop policy if exists "pages_select_public_or_staff" on public.pages;
create policy "pages_select_public_or_staff" on public.pages
  for select to anon, authenticated
  using (status = 'published' or public.is_editor_or_admin());

drop policy if exists "pages_write_editor_admin" on public.pages;
create policy "pages_write_editor_admin" on public.pages
  for all to authenticated
  using (public.is_editor_or_admin())
  with check (public.is_editor_or_admin());

-- ticker_items: public reads active, in-window items; editorial write.
drop policy if exists "ticker_select_public_or_staff" on public.ticker_items;
create policy "ticker_select_public_or_staff" on public.ticker_items
  for select to anon, authenticated
  using (
    public.is_editor_or_admin()
    or (
      is_active
      and (starts_at is null or starts_at <= now())
      and (ends_at is null or ends_at > now())
    )
  );

drop policy if exists "ticker_write_editor_admin" on public.ticker_items;
create policy "ticker_write_editor_admin" on public.ticker_items
  for all to authenticated
  using (public.is_editor_or_admin())
  with check (public.is_editor_or_admin());

-- ---------------------------------------------------------------------------
-- 7. Storage: `media` bucket for article images and site media
--    Public read (article images must load for everyone), editorial write.
--    Applied only where the Supabase `storage` schema exists, so this file
--    can also be dry-run against a plain Postgres for schema review.
--    Equivalent direct SQL, for reference:
--
--      insert into storage.buckets (id, name, public, file_size_limit,
--                                   allowed_mime_types)
--      values ('media', 'media', true, 10485760,
--              array['image/jpeg','image/png','image/webp','image/gif',
--                    'image/avif','image/svg+xml'])
--      on conflict (id) do nothing;
--
--      create policy "media_public_read" on storage.objects
--        for select to anon, authenticated using (bucket_id = 'media');
--      create policy "media_editor_insert" on storage.objects
--        for insert to authenticated
--        with check (bucket_id = 'media' and public.is_editor_or_admin());
--      create policy "media_editor_update" on storage.objects
--        for update to authenticated
--        using (bucket_id = 'media' and public.is_editor_or_admin())
--        with check (bucket_id = 'media' and public.is_editor_or_admin());
--      create policy "media_editor_delete" on storage.objects
--        for delete to authenticated
--        using (bucket_id = 'media' and public.is_editor_or_admin());
--
--    Notes:
--    * SVG uploads can carry scripts; if editors are not fully trusted,
--      remove 'image/svg+xml' from allowed_mime_types.
--    * Do not store private files in this bucket: it is world-readable.
--      Add a separate private bucket with owner-scoped policies if needed.
-- ---------------------------------------------------------------------------

do $$
begin
  if exists (select 1 from information_schema.schemata where schema_name = 'storage') then
    insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
    values (
      'media', 'media', true, 10485760,
      array['image/jpeg', 'image/png', 'image/webp', 'image/gif', 'image/avif', 'image/svg+xml']
    )
    on conflict (id) do nothing;

    execute 'drop policy if exists "media_public_read" on storage.objects';
    execute 'create policy "media_public_read" on storage.objects
               for select to anon, authenticated
               using (bucket_id = ''media'')';

    execute 'drop policy if exists "media_editor_insert" on storage.objects';
    execute 'create policy "media_editor_insert" on storage.objects
               for insert to authenticated
               with check (bucket_id = ''media'' and public.is_editor_or_admin())';

    execute 'drop policy if exists "media_editor_update" on storage.objects';
    execute 'create policy "media_editor_update" on storage.objects
               for update to authenticated
               using (bucket_id = ''media'' and public.is_editor_or_admin())
               with check (bucket_id = ''media'' and public.is_editor_or_admin())';

    execute 'drop policy if exists "media_editor_delete" on storage.objects';
    execute 'create policy "media_editor_delete" on storage.objects
               for delete to authenticated
               using (bucket_id = ''media'' and public.is_editor_or_admin())';
  end if;
end $$;

commit;
-- GistCosmos compatibility and contact inbox
alter table public.articles add column if not exists featured_image text;
alter table public.articles add column if not exists image_alt text;
alter table public.articles add column if not exists image_caption text;
alter table public.articles add column if not exists image_attribution text;
alter table public.articles add column if not exists is_editors_pick boolean not null default false;
alter table public.articles add column if not exists is_demo boolean not null default false;
alter table public.articles add column if not exists meta_title text;
alter table public.articles add column if not exists meta_description text;
alter table public.articles add column if not exists reading_time integer check (reading_time is null or reading_time > 0);

update public.articles set
  featured_image = coalesce(featured_image, cover_image_url),
  image_alt = coalesce(image_alt, cover_image_alt),
  meta_title = coalesce(meta_title, seo_title),
  meta_description = coalesce(meta_description, seo_description),
  reading_time = coalesce(reading_time, reading_time_minutes);

create table if not exists public.contact_messages (
  id uuid primary key default gen_random_uuid(),
  name text not null check (char_length(name) between 2 and 120),
  email text not null check (email ~* '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
  subject text not null check (char_length(subject) between 3 and 200),
  message text not null check (char_length(message) between 10 and 10000),
  status text not null default 'new' check (status in ('new','read','replied','archived')),
  created_at timestamptz not null default now()
);
alter table public.contact_messages enable row level security;
drop policy if exists "contact messages are editor readable" on public.contact_messages;
create policy "contact messages are editor readable" on public.contact_messages
  for select to authenticated using (public.is_editor_or_admin());
drop policy if exists "contact messages are editor manageable" on public.contact_messages;
create policy "contact messages are editor manageable" on public.contact_messages
  for update to authenticated using (public.is_editor_or_admin()) with check (public.is_editor_or_admin());
-- Public inserts happen only through the server route using the service-role key.
-- GistCosmos seed data
-- Idempotent: safe to re-run. Run AFTER 20261229000000_init.sql.
-- This file has NOT been applied to any live project. See supabase/README.md.
--
-- Deliberately NOT seeded: articles (no placeholder/fake stories), authors
-- (create real bylines in the admin), profiles (created from Auth signups),
-- newsletter subscribers, bookmarks, or media.
-- Ad slots are seeded DISABLED and legal pages as DRAFTS for review.

begin;

-- ---------------------------------------------------------------------------
-- Categories (12)
-- ---------------------------------------------------------------------------
insert into public.categories (slug, name, description, sort_order, is_active) values
  ('nigeria-news',     'Nigeria News',      'Headlines and developing stories from across Nigeria.', 10, true),
  ('world-news',       'World News',        'Major stories and curiosities from around the world.', 20, true),
  ('politics',         'Politics',          'Government, elections, policy and power plays.', 30, true),
  ('entertainment',    'Entertainment',     'Music, movies, shows and pop culture moments.', 40, true),
  ('celebrity-gist',   'Celebrity Gist',    'Celebrity news, relationships and social media buzz.', 50, true),
  ('sports',           'Sports',            'Football and other sports: results, transfers and drama.', 60, true),
  ('business-money',   'Business & Money',  'Markets, prices, jobs, hustle and personal finance.', 70, true),
  ('technology',       'Technology',        'Phones, apps, AI, internet culture and gadgets.', 80, true),
  ('health-lifestyle', 'Health & Lifestyle','Health, relationships, food, travel and everyday living.', 90, true),
  ('viral-trending',   'Viral & Trending',  'The stories everyone is talking about right now.', 100, true),
  ('crime-courts',     'Crime & Courts',    'Crime reports, court cases and public safety updates.', 110, true),
  ('explainers',       'Explainers',        'How things work and why the story matters, in plain language.', 120, true)
on conflict (slug) do update
  set name = excluded.name,
      description = excluded.description,
      sort_order = excluded.sort_order,
      is_active = excluded.is_active;

-- ---------------------------------------------------------------------------
-- Starter tags (edit freely in the admin)
-- ---------------------------------------------------------------------------
insert into public.tags (slug, name) values
  ('trending', 'Trending'),
  ('breaking', 'Breaking'),
  ('viral-video', 'Viral Video'),
  ('reactions', 'Reactions'),
  ('fact-check', 'Fact Check'),
  ('explained', 'Explained'),
  ('throwback', 'Throwback'),
  ('must-read', 'Must Read')
on conflict (slug) do update set name = excluded.name;

-- ---------------------------------------------------------------------------
-- Advertisement slots — ALL DISABLED until an ad provider is approved
-- ---------------------------------------------------------------------------
insert into public.advertisement_slots
  (slot_key, name, description, placement, provider, ad_code, width, height, is_enabled) values
  ('header_leaderboard', 'Header Leaderboard', 'Top of page, below the main header.', 'header', null, null, 728, 90, false),
  ('home_in_feed',       'Home In-Feed',       'Between story cards on the homepage.', 'home', null, null, 300, 250, false),
  ('article_top',        'Article Top',        'Above the article body.', 'article', null, null, 728, 90, false),
  ('article_in_content', 'Article In-Content', 'Inside the article body.', 'article', null, null, 300, 250, false),
  ('article_sidebar',    'Article Sidebar',    'Article page sidebar (desktop).', 'article', null, null, 300, 600, false),
  ('footer_banner',      'Footer Banner',      'Above the footer.', 'footer', null, null, 728, 90, false)
on conflict (slot_key) do nothing;
-- `do nothing` (not update) so re-seeding never re-disables or wipes a slot
-- an admin has already configured and enabled.

-- ---------------------------------------------------------------------------
-- Site settings (public rows are readable by the site; no secrets here)
-- ---------------------------------------------------------------------------
insert into public.site_settings (key, value, description, is_public) values
  ('site_name',        '"GistCosmos"'::jsonb, 'Public site name.', true),
  ('site_tagline',     '"Nigerian and world gist, explained."'::jsonb, 'Short tagline shown with the logo.', true),
  ('site_description', '"GistCosmos brings you trending Nigerian and world stories, celebrity gist, sports, business and explainers, checked before publishing."'::jsonb, 'Default meta description.', true),
  ('contact_email',    '""'::jsonb, 'Public contact email. Fill in before launch.', true),
  ('social_links',     '{"facebook":"","x":"","instagram":"","tiktok":"","youtube":"","whatsapp":""}'::jsonb, 'Public social profile URLs. Empty string hides the icon.', true),
  ('newsletter_enabled', 'true'::jsonb, 'Show newsletter signup forms.', true),
  ('ticker_enabled',     'true'::jsonb, 'Show the headline ticker when active items exist.', true),
  ('ads_enabled',        'false'::jsonb, 'Master ad switch. Keep off until slots are configured and approved.', true),
  ('comments_enabled',   'false'::jsonb, 'Reader comments. Off until moderation is in place.', true),
  ('maintenance_mode',   'false'::jsonb, 'When true, the public site shows a maintenance notice.', false)
on conflict (key) do nothing;
-- `do nothing` so re-seeding never overwrites live admin edits.

-- ---------------------------------------------------------------------------
-- Ticker items — editor-selected placeholders, INACTIVE.
-- Editors replace the headline/URL and activate them in the admin.
-- No fake headlines are seeded as live content.
-- ---------------------------------------------------------------------------
insert into public.ticker_items (headline, url, source_type, sort_order, is_active)
select v.headline, v.url, 'editor_selected', v.sort_order, false
from (values
  ('[Editor: replace with a selected headline]', null::text, 10),
  ('[Editor: replace with a selected headline]', null::text, 20),
  ('[Editor: replace with a selected headline]', null::text, 30)
) as v(headline, url, sort_order)
where not exists (
  select 1 from public.ticker_items t where t.headline = v.headline
);

-- ---------------------------------------------------------------------------
-- Static / legal pages — DRAFTS.
-- Placeholder bodies only: review, complete with real details, get proper
-- advice where needed, then publish from the admin. Nothing here is legal
-- advice and none of it is live until status is changed to 'published'.
-- ---------------------------------------------------------------------------
insert into public.pages (slug, title, body, status, is_legal, sort_order) values
  ('about', 'About GistCosmos',
   'TODO: Write the real About page: who runs GistCosmos, what it covers, and how stories are checked before publishing.',
   'draft', false, 10),
  ('contact', 'Contact Us',
   'TODO: Add the real contact email and any other contact channels, plus what readers should include when sending a tip or a correction request.',
   'draft', false, 20),
  ('privacy-policy', 'Privacy Policy',
   'TODO: Draft a real privacy policy covering accounts, bookmarks, newsletter emails, analytics, cookies, advertising partners, data retention, and how readers can request deletion of their data. Review before publishing.',
   'draft', true, 30),
  ('terms-of-service', 'Terms of Service',
   'TODO: Draft real terms covering acceptable use, accounts, content ownership, user submissions, disclaimers, and liability. Review before publishing.',
   'draft', true, 40),
  ('cookie-policy', 'Cookie Policy',
   'TODO: List the cookies and similar technologies the site actually uses (auth, analytics, advertising) and how readers can control them. Review before publishing.',
   'draft', true, 50),
  ('editorial-policy', 'Editorial Policy',
   'TODO: State how stories are sourced and verified, how headlines are written, how sponsored content is labelled, and the standard for corrections.',
   'draft', true, 60),
  ('corrections-policy', 'Corrections Policy',
   'TODO: Explain how readers report errors, how quickly corrections are reviewed, and how corrected articles are marked.',
   'draft', true, 70),
  ('disclaimer', 'Disclaimer',
   'TODO: Draft a disclaimer covering accuracy, external links, and that content is general information, not professional advice. Review before publishing.',
   'draft', true, 80)
on conflict (slug) do nothing;
-- `do nothing` so re-seeding never overwrites edited or published pages.

commit;
