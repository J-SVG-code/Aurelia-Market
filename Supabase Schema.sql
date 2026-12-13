-- =====================================================================
-- AURELIA MARKET — ESQUEMA SUPABASE (PostgreSQL + RLS + ANTIFRAUDE)
-- Copiar y pegar en el SQL Editor de tu proyecto en Supabase
-- =====================================================================

CREATE EXTENSION IF NOT EXISTS "pgcrypto";

-- 1. TIENDAS Y VENDEDORES (Tiendas Físicas + Independientes sin local)
CREATE TABLE IF NOT EXISTS public.stores (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  owner_user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  slug TEXT UNIQUE NOT NULL,
  seller_type TEXT NOT NULL CHECK (seller_type IN ('store', 'independent')),
  name TEXT NOT NULL,
  slogan TEXT DEFAULT '',
  whatsapp TEXT NOT NULL,
  bcv_rate NUMERIC(10,2) DEFAULT 52.50,
  shipping_fee NUMERIC(10,2) DEFAULT 5.00,
  free_shipping_min NUMERIC(10,2) DEFAULT 120.00,
  public_address TEXT DEFAULT '',
  public_gps_lat DOUBLE PRECISION,
  public_gps_lng DOUBLE PRECISION,
  kyc_status TEXT NOT NULL DEFAULT 'pending' CHECK (kyc_status IN ('pending', 'verified', 'rejected')),
  max_listings INTEGER NOT NULL DEFAULT 5,
  reports_count INTEGER NOT NULL DEFAULT 0,
  suspended BOOLEAN NOT NULL DEFAULT FALSE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 2. EXPEDIENTE KYC PRIVADO (Solo visible para el dueño al subir y para Admin/Autoridades)
CREATE TABLE IF NOT EXISTS public.seller_kyc_private (
  store_id UUID PRIMARY KEY REFERENCES public.stores(id) ON DELETE CASCADE,
  full_legal_name TEXT NOT NULL,
  id_number TEXT UNIQUE NOT NULL, -- Cédula / RIF único (evita multicuentas falsas)
  exact_address TEXT NOT NULL,
  gps_lat DOUBLE PRECISION NOT NULL,
  gps_lng DOUBLE PRECISION NOT NULL,
  id_photo_path TEXT NOT NULL,
  selfie_photo_path TEXT NOT NULL,
  proof_photo_path TEXT DEFAULT '', -- Obligatorio para vendedores sin tienda física
  daily_verification_code TEXT DEFAULT '',
  social_handle TEXT DEFAULT '',
  sworn_pledge_accepted BOOLEAN NOT NULL DEFAULT TRUE,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 3. PERFIL KYC DE COMPRADORES (Necesario para envíos por agencia MRW/Zoom/Tealca)
CREATE TABLE IF NOT EXISTS public.buyer_profiles (
  user_id UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  full_name TEXT NOT NULL,
  id_number TEXT UNIQUE NOT NULL,
  whatsapp TEXT NOT NULL,
  delivery_address TEXT NOT NULL,
  gps_lat DOUBLE PRECISION,
  gps_lng DOUBLE PRECISION,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 4. LISTA NEGRA ANTIFRAUDE (Bloquea re-registros de estafadores)
CREATE TABLE IF NOT EXISTS public.fraud_blacklist (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  id_number TEXT UNIQUE,
  email TEXT UNIQUE,
  whatsapp TEXT UNIQUE,
  reason TEXT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 5. PRODUCTOS MULTICATEGORÍA + PUBLICIDAD ECONÓMICA
CREATE TABLE IF NOT EXISTS public.products (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  store_id UUID NOT NULL REFERENCES public.stores(id) ON DELETE CASCADE,
  name TEXT NOT NULL,
  category TEXT NOT NULL CHECK (category IN (
    'Relojes', 'Cadenas', 'Lentes', 'Joyas', 'Zapatos', 'Camisas',
    'Pantalones & Shorts', 'Tecnología', 'Hogar', 'Accesorios', 'Otros'
  )),
  badge TEXT DEFAULT '',
  price NUMERIC(10,2) NOT NULL CHECK (price >= 0),
  old_price NUMERIC(10,2) DEFAULT 0,
  stock INTEGER NOT NULL DEFAULT 0 CHECK (stock >= 0),
  active BOOLEAN NOT NULL DEFAULT TRUE,
  is_promoted BOOLEAN NOT NULL DEFAULT FALSE,
  promo_plan TEXT DEFAULT '',
  promo_expires_at TIMESTAMPTZ,
  colors JSONB DEFAULT '[]'::jsonb,
  sizes JSONB DEFAULT '["Única"]'::jsonb,
  photos JSONB DEFAULT '[]'::jsonb,
  video_url TEXT DEFAULT '',
  description TEXT DEFAULT '',
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 6. PEDIDOS CON CUSTODIA (ESCROW), TOKEN 6 CARACTERES Y ENVÍO POR AGENCIA
CREATE TABLE IF NOT EXISTS public.orders (
  id TEXT PRIMARY KEY,
  store_id UUID NOT NULL REFERENCES public.stores(id),
  buyer_user_id UUID REFERENCES auth.users(id),
  buyer_name TEXT NOT NULL,
  buyer_id_number TEXT NOT NULL,
  buyer_whatsapp TEXT NOT NULL,
  delivery_address TEXT NOT NULL,
  delivery_mode TEXT NOT NULL CHECK (delivery_mode IN ('delivery', 'agency', 'pickup')),
  payment_method TEXT NOT NULL,
  items JSONB NOT NULL,
  total_usd NUMERIC(10,2) NOT NULL,
  status TEXT NOT NULL DEFAULT 'Pendiente por coordinar',
  escrow_protected BOOLEAN NOT NULL DEFAULT TRUE,
  escrow_status TEXT NOT NULL DEFAULT 'En Custodia',
  -- Token de 6 caracteres generado en servidor (solo visible para el comprador)
  delivery_token TEXT NOT NULL DEFAULT UPPER(SUBSTRING(REPLACE(gen_random_uuid()::text, '-', ''), 1, 6)),
  driver_link_token TEXT NOT NULL DEFAULT REPLACE(gen_random_uuid()::text, '-', ''),
  pin_attempts INTEGER NOT NULL DEFAULT 0,
  pin_locked BOOLEAN NOT NULL DEFAULT FALSE,
  -- Campos de Envío Nacional por Agencia (MRW, Zoom, Tealca, Domesa)
  courier_name TEXT DEFAULT '',
  tracking_code TEXT DEFAULT '',
  package_weight_grams INTEGER DEFAULT 0,
  packing_video_url TEXT DEFAULT '',
  auto_release_at TIMESTAMPTZ,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 7. REPORTES ANTIFRAUDE (Auto-suspende y agrega a lista negra al llegar a 3 reportes)
CREATE TABLE IF NOT EXISTS public.store_reports (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  store_id UUID NOT NULL REFERENCES public.stores(id) ON DELETE CASCADE,
  reporter_user_id UUID REFERENCES auth.users(id),
  order_id TEXT REFERENCES public.orders(id),
  reason TEXT NOT NULL,
  details TEXT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 8. FUNCIÓN Y TRIGGER: Bloqueo automático a los 3 reportes
CREATE OR REPLACE FUNCTION public.handle_new_store_report()
RETURNS TRIGGER AS $$
DECLARE
  v_count INTEGER;
  v_id_num TEXT;
  v_wa TEXT;
BEGIN
  SELECT COUNT(*) INTO v_count FROM public.store_reports WHERE store_id = NEW.store_id;
  UPDATE public.stores SET reports_count = v_count WHERE id = NEW.store_id;

  IF v_count >= 3 THEN
    UPDATE public.stores SET suspended = TRUE WHERE id = NEW.store_id;
    SELECT k.id_number, s.whatsapp INTO v_id_num, v_wa
    FROM public.stores s
    LEFT JOIN public.seller_kyc_private k ON k.store_id = s.id
    WHERE s.id = NEW.store_id;

    INSERT INTO public.fraud_blacklist (id_number, whatsapp, reason)
    VALUES (v_id_num, v_wa, 'Suspensión automática por acumular 3 reportes antifraude')
    ON CONFLICT DO NOTHING;
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

DROP TRIGGER IF EXISTS trg_store_report_check ON public.store_reports;
CREATE TRIGGER trg_store_report_check
AFTER INSERT ON public.store_reports
FOR EACH ROW EXECUTE FUNCTION public.handle_new_store_report();

-- 9. FUNCIÓN SEGURA PARA VALIDAR TOKEN DE ENTREGA (Máximo 3 intentos)
CREATE OR REPLACE FUNCTION public.verify_delivery_token(p_order_id TEXT, p_token TEXT)
RETURNS JSONB AS $$
DECLARE
  v_order public.orders%ROWTYPE;
BEGIN
  SELECT * INTO v_order FROM public.orders WHERE id = p_order_id FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Pedido no encontrado');
  END IF;
  IF v_order.pin_locked THEN
    RETURN jsonb_build_object('ok', false, 'error', 'Pedido congelado por 3 intentos fallidos');
  END IF;
  IF UPPER(REPLACE(p_token, '-', '')) = UPPER(REPLACE(v_order.delivery_token, '-', '')) THEN
    UPDATE public.orders
    SET status = 'Entregado', escrow_status = 'Liberado (Token Verificado)'
    WHERE id = p_order_id;
    RETURN jsonb_build_object('ok', true, 'message', 'Entrega confirmada y pago liberado');
  ELSE
    UPDATE public.orders
    SET pin_attempts = pin_attempts + 1,
        pin_locked = (pin_attempts + 1 >= 3),
        escrow_status = CASE WHEN pin_attempts + 1 >= 3 THEN 'CONGELADO (3 INTENTOS FALLIDOS)' ELSE escrow_status END
    WHERE id = p_order_id;
    RETURN jsonb_build_object('ok', false, 'attempts', v_order.pin_attempts + 1, 'locked', (v_order.pin_attempts + 1 >= 3));
  END IF;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- 10. ROW LEVEL SECURITY (RLS)
ALTER TABLE public.stores ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.seller_kyc_private ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.buyer_profiles ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.products ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.orders ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.store_reports ENABLE ROW LEVEL SECURITY;

-- Tiendas activas visibles públicamente; solo el dueño edita su tienda (sin poder quitarse suspended)
CREATE POLICY "Public read active stores" ON public.stores
  FOR SELECT USING (suspended = FALSE);
CREATE POLICY "Owner insert store" ON public.stores
  FOR INSERT WITH CHECK (auth.uid() = owner_user_id);

-- KYC privado: solo el vendedor inserta el suyo; nadie público puede leer cédulas/selfies
CREATE POLICY "Owner insert own KYC" ON public.seller_kyc_private
  FOR INSERT WITH CHECK (
    EXISTS (SELECT 1 FROM public.stores s WHERE s.id = store_id AND s.owner_user_id = auth.uid())
  );

-- Productos: visibles solo si la tienda NO está suspendida
CREATE POLICY "Public read active products" ON public.products
  FOR SELECT USING (
    active = TRUE AND EXISTS (SELECT 1 FROM public.stores s WHERE s.id = store_id AND s.suspended = FALSE)
  );
CREATE POLICY "Owner manage own products" ON public.products
  FOR ALL USING (
    EXISTS (SELECT 1 FROM public.stores s WHERE s.id = store_id AND s.owner_user_id = auth.uid() AND s.suspended = FALSE)
  );