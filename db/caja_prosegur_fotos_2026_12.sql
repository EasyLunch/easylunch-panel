-- Local Prosegur · fotos para los productos del local que no tenían (22/12/2026)
-- Fotos de Unsplash (licencia Unsplash: uso comercial gratis, sin atribución obligatoria), servidas desde su CDN.
-- Solo completa las que están vacías: una foto subida desde el panel no se pisa.
update public.caja_productos c set img = v.u, actualizado = now()
from (values
  (130, 'https://images.unsplash.com/photo-1559496417-e7f25cb247f3?w=600&h=450&fit=crop&q=70&auto=format'),
  (131, 'https://images.unsplash.com/photo-1634234498465-a3a63b112256?w=600&h=450&fit=crop&q=70&auto=format'),
  (132, 'https://images.unsplash.com/photo-1571867424485-ca624c51c157?w=600&h=450&fit=crop&q=70&auto=format'),
  (133, 'https://images.unsplash.com/photo-1570968915860-54d5c301fa9f?w=600&h=450&fit=crop&q=70&auto=format'),
  (134, 'https://images.unsplash.com/photo-1760175445000-0e01e193d1cd?w=600&h=450&fit=crop&q=70&auto=format'),
  (135, 'https://images.unsplash.com/photo-1620052087057-bfd8235f5874?w=600&h=450&fit=crop&q=70&auto=format'),
  (136, 'https://images.unsplash.com/photo-1772519597624-cd5284f318c4?w=600&h=450&fit=crop&q=70&auto=format'),
  (137, 'https://images.unsplash.com/photo-1635436338433-89747d0ca0ef?w=600&h=450&fit=crop&q=70&auto=format'),
  (138, 'https://images.unsplash.com/photo-1639151082235-406d8eb262b9?w=600&h=450&fit=crop&q=70&auto=format'),
  (139, 'https://images.unsplash.com/photo-1772134141698-c47b78663c55?w=600&h=450&fit=crop&q=70&auto=format'),
  (151, 'https://images.unsplash.com/photo-1565252556328-92ee4a9a0983?w=600&h=450&fit=crop&q=70&auto=format'),
  (152, 'https://images.unsplash.com/photo-1656690099946-51dd6d2e7ccf?w=600&h=450&fit=crop&q=70&auto=format'),
  (153, 'https://images.unsplash.com/photo-1501959915551-4e8d30928317?w=600&h=450&fit=crop&q=70&auto=format'),
  (154, 'https://images.unsplash.com/photo-1726443069397-66cf6ac430cc?w=600&h=450&fit=crop&q=70&auto=format'),
  (143, 'https://images.unsplash.com/photo-1647505794572-0a6d945d664d?w=600&h=450&fit=crop&q=70&auto=format'),
  (144, 'https://images.unsplash.com/photo-1606758184328-faab9a86f4d3?w=600&h=450&fit=crop&q=70&auto=format'),
  (145, 'https://images.unsplash.com/photo-1559141680-d0bd7bc5af84?w=600&h=450&fit=crop&q=70&auto=format'),
  (147, 'https://images.unsplash.com/photo-1608039783021-6116a558f0c5?w=600&h=450&fit=crop&q=70&auto=format'),
  (148, 'https://images.unsplash.com/photo-1624128082323-beb6b8b508db?w=600&h=450&fit=crop&q=70&auto=format'),
  (149, 'https://images.unsplash.com/photo-1609525313344-a56b96f20718?w=600&h=450&fit=crop&q=70&auto=format'),
  (150, 'https://images.unsplash.com/photo-1767065626217-5c0fc1c1c9b3?w=600&h=450&fit=crop&q=70&auto=format'),
  (155, 'https://images.unsplash.com/photo-1512621776951-a57141f2eefd?w=600&h=450&fit=crop&q=70&auto=format'),
  (156, 'https://images.unsplash.com/photo-1584947897804-408958123f1d?w=600&h=450&fit=crop&q=70&auto=format'),
  (157, 'https://images.unsplash.com/photo-1598515214211-89d3c73ae83b?w=600&h=450&fit=crop&q=70&auto=format'),
  (158, 'https://images.unsplash.com/photo-1679310249395-ae267ae0d273?w=600&h=450&fit=crop&q=70&auto=format'),
  (159, 'https://images.unsplash.com/photo-1467189386127-c4e5e31ee213?w=600&h=450&fit=crop&q=70&auto=format'),
  (160, 'https://images.unsplash.com/photo-1604953781841-004f1848ed3d?w=600&h=450&fit=crop&q=70&auto=format'),
  (161, 'https://images.unsplash.com/photo-1658238124104-f882e1721570?w=600&h=450&fit=crop&q=70&auto=format')
) v(id, u)
where c.id = v.id and c.local = 'prosegur' and coalesce(c.img, '') = '';
