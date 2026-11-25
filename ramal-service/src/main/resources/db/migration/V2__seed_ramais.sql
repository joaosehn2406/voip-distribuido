-- Ramais do diagrama da Central: 1001–1040 (origem) e 2001–2040 (destino).
INSERT INTO extensions (number, owner, department)
SELECT n::text, 'Ramal ' || n, 'origem'
FROM generate_series(1001, 1040) AS n
ON CONFLICT (number) DO NOTHING;

INSERT INTO extensions (number, owner, department)
SELECT n::text, 'Ramal ' || n, 'destino'
FROM generate_series(2001, 2040) AS n
ON CONFLICT (number) DO NOTHING;
