-- Display settings of an account. NULL until chosen: each device then keeps its own.
ALTER TABLE user ADD COLUMN theme TEXT CHECK (theme IN ('system', 'light', 'dark'));
ALTER TABLE user ADD COLUMN language TEXT CHECK (language IN ('ja', 'en'));
