-- Vigie Route 237 : zones de vigilance signalées par les conducteurs.
-- À coller une seule fois dans Supabase > SQL Editor, puis « Run ».
-- Ensuite, renseigner SRV.url et SRV.cle (clé « publishable ») en haut du script de index.html.
--
-- Principe : l'application n'a aucun accès direct aux tables. Elle passe par trois fonctions :
--   signaler_route(...)  enregistre une zone (position arrondie à ~500 m), avec des limites anti-abus ;
--   signaler_lieu(...)   en ville, enregistre l'état d'un carrefour (fluide, dense, bloqué) ;
--   zones_actives()      renvoie les zones non expirées, sans aucun identifiant d'appareil ;
--   voter_route(...)     « toujours là » prolonge la zone, deux « plus là » la suppriment.

create table if not exists public.alertes_route (
  id         bigint generated always as identity primary key,
  created_at timestamptz not null default now(),
  expire_at  timestamptz not null,
  type       text not null check (type in ('radar', 'bouchon', 'accident', 'obstacle', 'chaussee', 'bloque', 'dense', 'fluide')),
  lat        double precision not null,   -- arrondie à 0,005° : c'est une zone, pas un point exact
  lon        double precision not null,
  cap        smallint,                    -- sens de circulation du déclarant, en degrés (peut être nul)
  appareil   text not null,               -- identifiant aléatoire créé par l'application, sans lien avec la personne
  oui        integer not null default 0,
  non        integer not null default 0,
  lieu       text,                        -- en ville : identifiant du carrefour (ex. mvan) ; nul sur les routes
  cause      text                         -- en ville : accident, panne, inondation, travaux, marche ; ou nul
);
create index if not exists alertes_route_lieu on public.alertes_route (lieu, expire_at);
create index if not exists alertes_route_expire on public.alertes_route (expire_at);
create index if not exists alertes_route_appareil on public.alertes_route (appareil, created_at desc);

create table if not exists public.votes_route (
  alerte_id  bigint not null references public.alertes_route (id) on delete cascade,
  appareil   text not null,
  present    boolean not null,
  created_at timestamptz not null default now(),
  primary key (alerte_id, appareil)
);

-- Aucun accès direct aux tables depuis l'application.
alter table public.alertes_route enable row level security;
alter table public.votes_route enable row level security;
revoke all on public.alertes_route from anon, authenticated;
revoke all on public.votes_route from anon, authenticated;

-- Durée de vie d'une zone selon son type.
create or replace function public.duree_route(p_type text)
returns interval
language sql
immutable
as $$
  select case p_type
    when 'radar'    then interval '2 hours'
    when 'bouchon'  then interval '90 minutes'
    when 'bloque'   then interval '45 minutes'
    when 'dense'    then interval '45 minutes'
    when 'fluide'   then interval '30 minutes'
    when 'accident' then interval '3 hours'
    when 'obstacle' then interval '6 hours'
    else                 interval '3 days'
  end;
$$;

-- Enregistrer une zone. Renvoie 'ok', 'fusion', 'trop' ou 'invalide'.
create or replace function public.signaler_route(p_type text, p_lat double precision, p_lon double precision, p_cap integer, p_appareil text)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  v_lat double precision;
  v_lon double precision;
  v_id  bigint;
begin
  if p_type is null or p_type not in ('radar', 'bouchon', 'accident', 'obstacle', 'chaussee')
     or p_lat is null or p_lat not between 1.5 and 13.2      -- emprise du Cameroun
     or p_lon is null or p_lon not between 8.3 and 16.3
     or (p_cap is not null and p_cap not between 0 and 360)
     or p_appareil is null or char_length(p_appareil) not between 16 and 64 then
    return 'invalide';
  end if;

  -- Six signalements par heure au plus pour un même appareil.
  if (select count(*) from alertes_route where appareil = p_appareil and lieu is null and created_at > now() - interval '1 hour') >= 6 then
    return 'trop';
  end if;

  -- Ménage : les zones expirées depuis plus de 30 jours sont supprimées.
  delete from alertes_route where expire_at < now() - interval '30 days';

  v_lat := round((p_lat / 0.005)::numeric) * 0.005;
  v_lon := round((p_lon / 0.005)::numeric) * 0.005;

  -- Une zone du même type existe déjà à proximité : on la prolonge au lieu d'en créer une autre.
  select id into v_id from alertes_route
   where type = p_type and lieu is null and expire_at > now()
     and abs(lat - v_lat) < 0.011 and abs(lon - v_lon) < 0.011
   order by created_at desc limit 1;
  if v_id is not null then
    update alertes_route
       set expire_at = now() + duree_route(p_type),
           oui = oui + (case when appareil = p_appareil then 0 else 1 end)
     where id = v_id;
    return 'fusion';
  end if;

  insert into alertes_route (expire_at, type, lat, lon, cap, appareil)
  values (now() + duree_route(p_type), p_type, v_lat, v_lon, p_cap, p_appareil);
  return 'ok';
end;
$$;

-- En ville : état d'un carrefour (fluide, dense, bloque). Le nouveau signalement remplace le précédent.
-- Renvoie 'ok', 'trop' ou 'invalide'.
create or replace function public.signaler_lieu(p_lieu text, p_etat text, p_cause text, p_lat double precision, p_lon double precision, p_appareil text)
returns text
language plpgsql
security definer
set search_path = public
as $$
begin
  if p_lieu is null or p_lieu !~ '^[a-z0-9-]{2,40}$'
     or p_etat is null or p_etat not in ('bloque', 'dense', 'fluide')
     or (p_cause is not null and p_cause not in ('accident', 'panne', 'inondation', 'travaux', 'marche'))
     or p_lat is null or p_lat not between 1.5 and 13.2
     or p_lon is null or p_lon not between 8.3 and 16.3
     or p_appareil is null or char_length(p_appareil) not between 16 and 64 then
    return 'invalide';
  end if;

  -- Vingt signalements de carrefour par heure au plus pour un même appareil.
  if (select count(*) from alertes_route where appareil = p_appareil and lieu is not null and created_at > now() - interval '1 hour') >= 20 then
    return 'trop';
  end if;

  update alertes_route set expire_at = now() where lieu = p_lieu and expire_at > now();
  insert into alertes_route (expire_at, type, lat, lon, appareil, lieu, cause)
  values (now() + duree_route(p_etat), p_etat, p_lat, p_lon, p_appareil, p_lieu, case when p_etat = 'fluide' then null else p_cause end);
  return 'ok';
end;
$$;

-- Zones non expirées. Aucun identifiant d'appareil ne sort de la base.
drop function if exists public.zones_actives();
create or replace function public.zones_actives()
returns table (id bigint, type text, lat double precision, lon double precision, cap smallint, age integer, oui integer, non integer, lieu text, cause text)
language sql
security definer
set search_path = public
stable
as $$
  select a.id, a.type, a.lat, a.lon, a.cap,
         (extract(epoch from now() - a.created_at) / 60)::integer as age,   -- en minutes
         a.oui, a.non, a.lieu, a.cause
    from alertes_route a
   where a.expire_at > now()
   order by a.created_at desc
   limit 500;
$$;

-- Répondre « toujours là » (true) ou « plus là » (false). Renvoie 'ok', 'deja' ou 'invalide'.
create or replace function public.voter_route(p_id bigint, p_present boolean, p_appareil text)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  v record;
begin
  if p_id is null or p_present is null or p_appareil is null or char_length(p_appareil) not between 16 and 64 then
    return 'invalide';
  end if;
  select * into v from alertes_route where id = p_id and expire_at > now();
  if not found then return 'invalide'; end if;

  -- Le déclarant ne confirme pas sa propre zone, mais il peut la lever.
  if v.appareil = p_appareil then
    if p_present then return 'deja'; end if;
    update alertes_route set expire_at = now() where id = p_id;
    return 'ok';
  end if;

  insert into votes_route (alerte_id, appareil, present) values (p_id, p_appareil, p_present)
  on conflict do nothing;
  if not found then return 'deja'; end if;

  if p_present then
    update alertes_route
       set oui = oui + 1, expire_at = greatest(expire_at, now() + duree_route(type) / 2)
     where id = p_id;
  else
    -- Deux « plus là » venant d'appareils différents suppriment la zone.
    update alertes_route
       set non = non + 1, expire_at = case when non + 1 >= 2 then now() else expire_at end
     where id = p_id;
  end if;
  return 'ok';
end;
$$;

revoke all on function public.signaler_route(text, double precision, double precision, integer, text) from public;
revoke all on function public.zones_actives() from public;
revoke all on function public.voter_route(bigint, boolean, text) from public;
grant execute on function public.signaler_route(text, double precision, double precision, integer, text) to anon, authenticated;
grant execute on function public.zones_actives() to anon, authenticated;
revoke all on function public.signaler_lieu(text, text, text, double precision, double precision, text) from public;
grant execute on function public.signaler_lieu(text, text, text, double precision, double precision, text) to anon, authenticated;
grant execute on function public.voter_route(bigint, boolean, text) to anon, authenticated;

-- Propositions des utilisateurs : carrefour manquant ('ajout') ou nom/emplacement faux ('correction').
-- Elles ne modifient rien automatiquement : elles se lisent dans Supabase > Table Editor > propositions_lieu,
-- et les bonnes sont ensuite intégrées à la liste des carrefours de l'application.
create table if not exists public.propositions_lieu (
  id         bigint generated always as identity primary key,
  created_at timestamptz not null default now(),
  genre      text not null check (genre in ('ajout', 'correction')),
  lieu       text not null,
  nom        text not null,
  note       text,
  lat        double precision not null,
  lon        double precision not null,
  ville      text not null,
  appareil   text not null,
  traitee    boolean not null default false
);
alter table public.propositions_lieu enable row level security;
revoke all on public.propositions_lieu from anon, authenticated;

-- Renvoie 'ok', 'trop' ou 'invalide'. Vingt propositions par jour au plus pour un même appareil.
create or replace function public.proposer_lieu(p_genre text, p_lieu text, p_nom text, p_note text, p_lat double precision, p_lon double precision, p_ville text, p_appareil text)
returns text
language plpgsql
security definer
set search_path = public
as $$
begin
  if p_genre is null or p_genre not in ('ajout', 'correction')
     or p_lieu is null or p_lieu !~ '^[a-z0-9-]{2,40}$'
     or p_nom is null or char_length(btrim(p_nom)) not between 2 and 60
     or (p_note is not null and char_length(p_note) > 140)
     or p_lat is null or p_lat not between 1.5 and 13.2
     or p_lon is null or p_lon not between 8.3 and 16.3
     or p_ville is null or p_ville !~ '^[a-z]{2,10}$'
     or p_appareil is null or char_length(p_appareil) not between 16 and 64 then
    return 'invalide';
  end if;
  if (select count(*) from propositions_lieu where appareil = p_appareil and created_at > now() - interval '1 day') >= 20 then
    return 'trop';
  end if;
  insert into propositions_lieu (genre, lieu, nom, note, lat, lon, ville, appareil)
  values (p_genre, p_lieu, btrim(p_nom), nullif(btrim(p_note), ''), p_lat, p_lon, p_ville, p_appareil);
  return 'ok';
end;
$$;
revoke all on function public.proposer_lieu(text, text, text, text, double precision, double precision, text, text) from public;
grant execute on function public.proposer_lieu(text, text, text, text, double precision, double precision, text, text) to anon, authenticated;
